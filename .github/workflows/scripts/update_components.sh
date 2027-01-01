#!/usr/bin/env bash

if [[ -z "${PR_BRANCH}" ]]; then
    PR_BRANCH="flux-image-updates"
fi

if [[ -z "${SOURCE_CLUSTER}" ]]; then
    SOURCE_CLUSTER="production"
fi

if [[ -z "${DESTINATION_CLUSTER}" ]]; then
    DESTINATION_CLUSTER="production"
fi

numberOfChanges=0

function artifacthub_version() {
    local repo="$1"
    curl "https://artifacthub.io/api/v1/packages/helm/${repo}" \
        --request "GET" \
        --header "accept: application/json" \
        --silent |
        jq -er '.version // empty'
}

# Newest x.y.z on ArtifactHub with the major of $2 and a minor at most $3 above it.
function artifacthub_version_capped() {
    local repo="$1"
    local base="$2"
    local step="$3"
    curl "https://artifacthub.io/api/v1/packages/helm/${repo}" \
        --request "GET" \
        --header "accept: application/json" \
        --silent |
        jq -er --arg base "${base}" --argjson step "${step}" '
            def parse: ltrimstr("v") | split(".") | map(tonumber);
            ($base | parse) as $b
            | [.available_versions[].version
                | select(test("^v?[0-9]+\\.[0-9]+\\.[0-9]+$"))
                | {v: ., p: parse}
                | select(.p[0] == $b[0] and .p[1] <= $b[1] + $step)]
            | if length == 0 then empty else (max_by(.p) | .v) end'
}

function github_version() {
    local repo="$1"
    local auth=()
    if [[ -n "${GITHUB_TOKEN}" ]]; then
        auth=(--header "Authorization: Bearer ${GITHUB_TOKEN}")
    fi

    # Prefer the published release, fall back to the newest tag for repos that
    # tag without cutting GitHub releases.
    curl "https://api.github.com/repos/${repo}/releases/latest" \
        --request "GET" \
        --header "Accept: application/vnd.github.v3+json" \
        "${auth[@]}" \
        --silent |
        jq -er '.tag_name // empty' ||
        curl "https://api.github.com/repos/${repo}/tags" \
            --request "GET" \
            --header "Accept: application/vnd.github.v3+json" \
            "${auth[@]}" \
            --silent |
        jq -er '.[0].name // empty'
}

# Print "url tag-template" for every OCIRepository whose tag is set from the
# given versions.yaml key. ArtifactHub can list a chart version before the OCI
# registry that Flux pulls from has it, so the tag is checked there too.
function oci_sources() {
    local key="$1"
    local file name template url
    while read -r file; do
        name=$(awk '/^  name:/ {print $2; exit}' "${file}")
        template=$(awk '/^    tag:/ {print $2; exit}' "${file}")
        url=$(grep -rlx --include '*.yaml' "  name: ${name}" \
            "${GITHUB_WORKSPACE}/components" "${GITHUB_WORKSPACE}/clusters/${SOURCE_CLUSTER}" |
            xargs -r grep -l '^kind: OCIRepository$' |
            xargs -r awk '/^  url: oci:\/\// {print $2; exit}')
        if [[ -n "${url}" ]]; then
            echo "${url} ${template}"
        fi
    done < <(grep -rlE --include '*.yaml' "^    tag: [A-Za-z0-9._-]*\\$\\{${key}\\}" \
        "${GITHUB_WORKSPACE}/components" "${GITHUB_WORKSPACE}/clusters/${SOURCE_CLUSTER}" |
        xargs -r grep -l '^kind: OCIRepository$')
}

# Succeed when the tag exists in the OCI repository, pulling anonymously.
function oci_tag_exists() {
    local ref="${1#oci://}"
    local tag="$2"
    local host="${ref%%/*}"
    local repo="${ref#*/}"
    local manifest="https://${host}/v2/${repo}/manifests/${tag}"
    local accept="application/vnd.oci.image.index.v1+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json"
    local challenge realm service token status
    local auth=()

    # Registries answer an anonymous pull with a bearer challenge that names
    # where to fetch a pull token.
    challenge=$(curl "${manifest}" --head --silent --header "Accept: ${accept}" |
        tr -d '\r' | grep -i '^www-authenticate: bearer')
    if [[ -n "${challenge}" ]]; then
        realm=$(sed -nE 's/.*realm="([^"]*)".*/\1/p' <<<"${challenge}")
        service=$(sed -nE 's/.*service="([^"]*)".*/\1/p' <<<"${challenge}")
        token=$(curl "${realm}" --get --silent \
            --data-urlencode "service=${service}" \
            --data-urlencode "scope=repository:${repo}:pull" |
            jq -er '.token // .access_token // empty') || return 1
        auth=(--header "Authorization: Bearer ${token}")
    fi

    status=$(curl "${manifest}" --head --silent --output /dev/null --write-out '%{http_code}' \
        --header "Accept: ${accept}" "${auth[@]}")
    [[ "${status}" == 200 ]]
}

# Succeed when version $1 sorts after version $2. A leading v is ignored.
function is_newer() {
    local a="${1#v}" b="${2#v}"
    [[ "${a}" != "${b}" && "$(printf '%s\n%s\n' "${a}" "${b}" | sort -V | tail -n 1)" == "${a}" ]]
}

function get_version() {
    local push=false
    git config --global user.name 'github-actions[bot]'
    git config --global user.email '41898282+github-actions[bot]@users.noreply.github.com'
    git fetch
    git checkout -t "origin/${PR_BRANCH}" -b "${PR_BRANCH}" || git checkout -b "${PR_BRANCH}"

    while read -r entry; do
        local file=$(echo ${entry} | awk '{split($1,a,":"); print a[1]}')
        local line=$(echo ${entry} | awk '{split($1,a,":"); print a[2]}')
        local current=$(echo ${entry} | awk '{print $3}')
        local url=$(echo ${entry} | grep -Eo 'https://[^ >]+')
        local repo=$(echo ${url} | sed 's/\/releases.*$//' | awk '{n=split($1,a,"/"); print a[n-1]"/"a[n]}')
        local package_name=${repo##*/}

        if [[ "${current}" ]]; then
            if [[ "${SOURCE_CLUSTER}" == "${DESTINATION_CLUSTER}" ]]; then
                # Pick the datasource from the URL host. Some GitHub org/repo
                # pairs also resolve to an unrelated ArtifactHub Helm chart, so
                # querying ArtifactHub for a GitHub URL returns the chart
                # version instead of the release tag.
                if [[ "${url}" == *github.com* ]]; then
                    newest=$(github_version "${repo}") || {
                        echo "Version for $package_name not found. $current"
                        continue
                    }
                elif [[ "${entry}" =~ max-minor-step=([0-9]+) ]]; then
                    # Step from main, so an unmerged bump is never stepped past.
                    local step="${BASH_REMATCH[1]}"
                    local base=$(git show "origin/main:${file#"${GITHUB_WORKSPACE}"/}" |
                        awk -v k="$(echo ${entry} | awk '{print $2}')" '$1 == k {print $2; exit}')
                    newest=$(artifacthub_version_capped "${repo}" "${base:-${current}}" "${step}") || {
                        echo "Version for $package_name not found. $current"
                        continue
                    }
                else
                    newest=$(artifacthub_version "${repo}") || {
                        echo "Version for $package_name not found. $current"
                        continue
                    }
                fi
            else
                # Update versions in destination cluster with versions in source cluster
                newest="${current}"
                file=$(echo ${file} | sed 's/'${SOURCE_CLUSTER}'/'${DESTINATION_CLUSTER}'/')
                if [[ -f "${file}" ]]; then
                    current=$(grep "${repo}" "${file}" | awk '{print $2}')
                fi
            fi

            if [[ "${newest}" == *beta* || "${newest}" == *alpha* || "${newest}" == *rc* ]]; then
                printf "Skipping %s for %s - Current %s\n" "${newest}" "${package_name}" "${current}"
                continue
            fi

            # Reject version strings that are not a plain tag. The value is
            # fed to the file rewrite below; anything with shell or sed
            # metacharacters must never reach it.
            if ! [[ "${newest}" =~ ^[A-Za-z0-9][A-Za-z0-9._/+-]*$ ]]; then
                printf "Skipping %s - unexpected version string: %s\n" "${package_name}" "${newest}"
                continue
            fi

            # ArtifactHub and GitHub can still report an older version for a while after a release,
            # so a lookup only ever moves a version forward.
            if [[ "${SOURCE_CLUSTER}" == "${DESTINATION_CLUSTER}" && "${current}" && "${newest}" ]] &&
                ! is_newer "${newest}" "${current}"; then
                printf "No new version available for %s - Current %s, found %s\n" "${package_name}" "${current}" "${newest}"
                continue
            fi

            # Compare versions
            if [[ "${current}" && "${newest}" && "${current}" != "${newest}" ]]; then
                local key=$(echo ${entry} | awk '{print $2}')
                local missing=false
                while read -r oci_url template; do
                    local oci_tag="${template//"\${${key%:}}"/${newest}}"
                    if ! oci_tag_exists "${oci_url}" "${oci_tag}"; then
                        printf "Skipping %s %s - tag %s not found in %s\n" "${package_name}" "${newest}" "${oci_tag}" "${oci_url}"
                        missing=true
                    fi
                done < <(oci_sources "${key%:}")
                if [[ "${missing}" == true ]]; then
                    continue
                fi

                # Update file, create branch and commit change
                printf "New version for %s available: %s -> %s\n" "${package_name}" "${current}" "${newest}"
                find="$(echo ${entry} | awk '{print $2}') ${current}"
                replace="$(echo ${entry} | awk '{print $2}') ${newest}"
                # Replace the value on its own line only, treating both the old
                # and new strings as literal data (index/substr, not a regex),
                # so a crafted version string cannot inject sed or shell code.
                tmp=$(mktemp)
                old="${find}" new="${replace}" ln="${line}" awk '
                    NR==(ENVIRON["ln"]+0) {
                        o=ENVIRON["old"]; n=ENVIRON["new"]
                        i=index($0, o)
                        if (i>0) $0=substr($0,1,i-1) n substr($0, i+length(o))
                    }
                    { print }
                ' "${file}" > "${tmp}" && mv "${tmp}" "${file}"
                git add "${file}"
                git commit -m "chore(${SOURCE_CLUSTER}): update ${package_name} from ${current} to ${newest}"
                push=true
            else
                printf "No new version available for %s - Current %s\n" "${package_name}" "${current}"
            fi
        else
            printf "Could not find package version locally."
        fi
    done < <(grep -rn -E 'artifacthub.io|github.com' ${GITHUB_WORKSPACE}'/clusters/'${SOURCE_CLUSTER} --exclude-dir 'flux-system' | grep -v -e "tag:")

    if [[ "${push}" == true ]]; then
        echo "push"
        git push --set-upstream origin "${PR_BRANCH}"
        numberOfChanges=$((numberOfChanges + 1))
    fi
}

get_version
if [[ -n $CI ]]; then
    echo "numberOfChanges=$numberOfChanges" >>$GITHUB_OUTPUT
fi
