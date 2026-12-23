#!/bin/bash

# Lists every running container, shows which ones have a newer image, and
# updates the selected ones with `docker compose pull && docker compose up -d`.
#
# The compose file, project name and directory come from the labels compose puts
# on each container, so it works from any directory and with several compose
# files in one folder (emby/).
#
# Only the tag in the compose file is checked: `app:latest` follows new
# releases, `app:v1.2.3` stays on v1.2.3 until the file is edited.

set -uo pipefail

SEP=$'\x1f'

die() {
    echo "Error: $*" >&2
    exit 1
}

command -v jq >/dev/null || die "jq is not installed"
command -v curl >/dev/null || die "curl is not installed"
docker compose version >/dev/null 2>&1 || die "the docker compose plugin is not installed"

if [[ -t 1 ]]; then
    GREEN=$'\e[32m' YELLOW=$'\e[33m' RED=$'\e[31m' DIM=$'\e[2m' BOLD=$'\e[1m' RESET=$'\e[0m'
else
    GREEN='' YELLOW='' RED='' DIM='' BOLD='' RESET=''
fi

# Runs docker compose exactly as the stack was started.
# Usage: compose <stack key> <compose args...>
compose() {
    local project dir files env_files file
    IFS=$SEP read -r project dir files env_files <<<"$1"
    shift

    local args=(-p "$project" --project-directory "$dir")
    local list
    IFS=, read -ra list <<<"$files"
    for file in "${list[@]}"; do args+=(-f "$file"); done
    IFS=, read -ra list <<<"$env_files"
    for file in "${list[@]}"; do args+=(--env-file "$file"); done

    (cd "$dir" && docker compose "${args[@]}" "$@") </dev/null
}

# Prints "<image><SEP><digest><SEP><error>".
# Only sends HEAD requests: they do not count against Docker Hub's pull limit,
# while `docker manifest` and `docker buildx imagetools` download manifests.
remote_digest() {
    local image=$1 registry repo tag=latest auth_key
    result() { printf '%s\n' "$image$SEP$1$SEP$2"; }

    # Pinned by digest, so there is nothing newer to find.
    [[ $image != *@* ]] || { result "${image##*@}" ''; return; }

    repo=$image
    [[ ${repo##*/} != *:* ]] || { tag=${repo##*:} repo=${repo%:*}; }
    registry=${repo%%/*}
    if [[ $repo == */* && ($registry == *[.:]* || $registry == localhost) ]]; then
        repo=${repo#*/}
    else
        registry=docker.io
    fi
    auth_key=$registry
    if [[ $registry == docker.io ]]; then
        [[ $repo == */* ]] || repo="library/$repo"
        registry=registry-1.docker.io auth_key=https://index.docker.io/v1/
    fi

    # Login saved by `docker login`, if any. Headers go through stdin so
    # credentials never show up in the process list.
    local basic='' token='' headers status digest challenge realm service
    basic=$(jq -r --arg k "$auth_key" '.auths[$k].auth // empty' "${DOCKER_CONFIG:-$HOME/.docker}/config.json" 2>/dev/null)

    head_manifest() {
        headers=$(printf '%s\n' "$1" \
            'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' |
            curl -sIL --max-time 30 -H @- "https://$registry/v2/$repo/manifests/$tag" | tr -d '\r')
        status=$(awk '/^HTTP\// {s = $2} END {print s}' <<<"$headers")
    }

    head_manifest ''
    if [[ $status == 401 ]]; then
        challenge=$(grep -i '^www-authenticate:' <<<"$headers" | tail -n1)
        if [[ $challenge =~ [Rr]ealm=\"(https://[^\"]+)\" ]]; then
            realm=${BASH_REMATCH[1]}
            service=''
            [[ $challenge =~ service=\"([^\"]+)\" ]] && service=${BASH_REMATCH[1]}
            token=$(printf '%s\n' "${basic:+Authorization: Basic $basic}" |
                curl -s --max-time 30 -H @- -G "$realm" \
                    --data-urlencode "service=$service" --data-urlencode "scope=repository:$repo:pull" |
                jq -r '.token // .access_token // empty' 2>/dev/null)
            [[ -z $token ]] || head_manifest "Authorization: Bearer $token"
        elif [[ -n $basic ]]; then
            head_manifest "Authorization: Basic $basic"
        fi
    fi

    digest=$(awk 'tolower($1) == "docker-content-digest:" {d = $2} END {print d}' <<<"$headers")
    case $status in
    200) if [[ $digest == sha256:* ]]; then result "$digest" ''; else result '' 'registry sent no digest'; fi ;;
    401 | 403) result '' 'access denied' ;;
    404) result '' 'tag not found in registry' ;;
    429) result '' 'registry rate limit, try again later' ;;
    '') result '' 'cannot reach registry' ;;
    *) result '' "registry returned HTTP $status" ;;
    esac
}
export -f remote_digest
export SEP

### Collect running containers

ids=$(docker ps -q --no-trunc) || die "cannot talk to the docker daemon"
[[ -n $ids ]] || die "no running containers"

# shellcheck disable=SC2086
containers=$(docker inspect $ids | jq -r --arg sep "$SEP" '
    map((.Config.Labels // {}) as $l | {
        name: (.Name | ltrimstr("/")), id: .Image, image: .Config.Image,
        service: ($l["com.docker.compose.service"] // ""),
        project: ($l["com.docker.compose.project"] // ""),
        dir: ($l["com.docker.compose.project.working_dir"] // ""),
        files: ($l["com.docker.compose.project.config_files"] // ""),
        env: ($l["com.docker.compose.project.environment_file"] // ""),
        oneoff: ($l["com.docker.compose.oneoff"] // "False")
    })
    | map(select(.oneoff != "True"))
    | sort_by(.project == "", .project, .name)[]
    | [.name, .id, .image, .service, .project, .dir, .files, .env]
    | join($sep)')
[[ -n $containers ]] || die "could not read the running containers"

names=() image_ids=() running=() services=() stacks=() projects=() wanted=() notes=()
declare -A stack_config stack_error

while IFS=$SEP read -r name image_id image service project dir files env_files; do
    stack="$project$SEP$dir$SEP$files$SEP$env_files"
    want=$image
    note=''

    if [[ -z $project ]]; then
        note='not started by compose'
    else
        # What `up -d` would use now, which may differ from what is running.
        if [[ -z ${stack_config[$stack]+x} ]]; then
            stack_error[$stack]=''
            IFS=, read -ra list <<<"$files"
            for file in "${list[@]}"; do
                [[ -r $file ]] || stack_error[$stack]="cannot read $file"
            done
            stack_config[$stack]=''
            if [[ -z ${stack_error[$stack]} ]]; then
                stack_config[$stack]=$(compose "$stack" --profile '*' config --format json 2>/dev/null |
                    jq -c '.services | map_values({image, build: has("build")})') ||
                    stack_error[$stack]='compose file does not load'
            fi
        fi

        if [[ -n ${stack_error[$stack]} ]]; then
            note=${stack_error[$stack]}
        else
            want=$(jq -r --arg s "$service" '
                .[$s] | if . == null then "missing" elif .build then "build" else .image end
            ' <<<"${stack_config[$stack]}")
            case $want in
            missing) want=$image note='service is no longer in the compose file' ;;
            build) want=$image note='built locally' ;;
            esac
        fi
    fi

    names+=("$name") image_ids+=("$image_id") running+=("$image") services+=("$service")
    stacks+=("$stack") projects+=("${project:--}") wanted+=("$want") notes+=("$note")
done <<<"$containers"

### Compare with the registries

echo "Checking ${#names[@]} running containers for updates..."

declare -A remote remote_error
while IFS=$SEP read -r image digest error; do
    remote[$image]=$digest remote_error[$image]=$error
done < <(
    for i in "${!names[@]}"; do
        [[ -n ${notes[i]} ]] || printf '%s\0' "${wanted[i]}"
    done | sort -zu | xargs -0 -r -n1 -P8 bash -c 'remote_digest "$1"' _
)

updatable=() rows=()
for i in "${!names[@]}"; do
    number='' color=''
    if [[ -n ${notes[i]} ]]; then
        status="skipped: ${notes[i]}" color=$DIM
    elif [[ ${wanted[i]} != "${running[i]}" ]]; then
        status="compose file changed (running ${running[i]})" color=$YELLOW
        updatable+=("$i") number=${#updatable[@]}
    elif [[ -z ${remote[${wanted[i]}]:-} ]]; then
        status="check failed: ${remote_error[${wanted[i]}]:-registry lookup}" color=$RED
    else
        # Uses the image the container runs, not the local tag, so an image that
        # was pulled but never applied still counts as an update.
        local_digests=$(docker image inspect "${image_ids[i]}" --format '{{.Id}} {{join .RepoDigests " "}}' 2>/dev/null)
        if [[ -z $local_digests ]]; then
            status='check failed: local image is gone' color=$RED
        elif [[ $local_digests == *"${remote[${wanted[i]}]}"* ]]; then
            status='up to date' color=$GREEN
        else
            status='update available' color=$YELLOW
            updatable+=("$i") number=${#updatable[@]}
        fi
    fi
    rows+=("$number$SEP${projects[i]}$SEP${names[i]}$SEP${wanted[i]}$SEP$status$SEP$color")
done

### Show the list

w_project=5 w_name=9 w_image=5
for i in "${!names[@]}"; do
    ((${#projects[i]} > w_project)) && w_project=${#projects[i]}
    ((${#names[i]} > w_name)) && w_name=${#names[i]}
    ((${#wanted[i]} > w_image)) && w_image=${#wanted[i]}
done

format="%3s  %-${w_project}s  %-${w_name}s  %-${w_image}s  %s\n"
echo
# shellcheck disable=SC2059
printf "$BOLD$format$RESET" '#' STACK CONTAINER IMAGE STATUS
for row in "${rows[@]}"; do
    IFS=$SEP read -r number project name image status color <<<"$row"
    # shellcheck disable=SC2059
    printf "$format" "$number" "$project" "$name" "$image" "$color$status$RESET"
done
echo

if ((${#updatable[@]} == 0)); then
    if [[ ${rows[*]} == *"check failed"* ]]; then
        echo "No updates found, but some checks failed."
        exit 1
    fi
    echo "Nothing to update."
    exit 0
fi

### Select

selected=()
while ((${#selected[@]} == 0)); do
    read -rp "Update which? [a = all, numbers like 1 3 5-7, q = quit]: " answer || { echo; exit 0; }
    case $answer in
    q | Q) exit 0 ;;
    a | A | all) selected=("${updatable[@]}") ;;
    *)
        for part in ${answer//,/ }; do
            if [[ $part =~ ^([0-9]{1,4})(-([0-9]{1,4}))?$ ]]; then
                from=$((10#${BASH_REMATCH[1]}))
                to=$((10#${BASH_REMATCH[3]:-$from}))
                if ((from >= 1 && from <= to && to <= ${#updatable[@]})); then
                    for ((n = from; n <= to; n++)); do selected+=("${updatable[n - 1]}"); done
                    continue
                fi
            fi
            echo "Invalid selection: $part"
            selected=()
            break
        done
        ;;
    esac
done

### Update, one compose run per stack

declare -A stack_services
order=()
for i in "${selected[@]}"; do
    stack=${stacks[i]}
    [[ -n ${stack_services[$stack]+x} ]] || order+=("$stack")
    [[ " ${stack_services[$stack]:-} " == *" ${services[i]} "* ]] ||
        stack_services[$stack]="${stack_services[$stack]:-} ${services[i]}"
done

failed=()
for stack in "${order[@]}"; do
    read -ra targets <<<"${stack_services[$stack]}"
    label="${stack%%"$SEP"*} (${targets[*]})"
    echo
    echo "$BOLD==> $label$RESET"
    if ! { compose "$stack" pull "${targets[@]}" && compose "$stack" up -d "${targets[@]}"; }; then
        failed+=("$label")
    fi
done

echo
if ((${#failed[@]})); then
    echo "${RED}Failed:$RESET"
    printf '  %s\n' "${failed[@]}"
    exit 1
fi
echo "${GREEN}Done.$RESET Old images are kept; remove them with: docker image prune"
