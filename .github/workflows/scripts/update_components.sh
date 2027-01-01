#!/usr/bin/env bash
set -euo pipefail

: "${GITHUB_WORKSPACE:?}" "${GITHUB_OUTPUT:?}" "${PR_BRANCH:?}"

readonly CLUSTER="production"
readonly VERSIONS_FILE="clusters/${CLUSTER}/versions.yaml"

changed=false

function artifacthub_package() {
    local repo="$1"
    curl "https://artifacthub.io/api/v1/packages/helm/${repo}" \
        --request "GET" \
        --header "accept: application/json" \
        --silent
}

function artifacthub_version() {
    local repo="$1"
    artifacthub_package "${repo}" | jq -er '.version // empty'
}

# Newest x.y.z on ArtifactHub with the major of $2 and a minor at most $3 above it.
function artifacthub_version_capped() {
    local repo="$1" base="$2" step="$3"
    artifacthub_package "${repo}" |
        jq -er --arg base "${base}" --argjson step "${step}" '
            def parse: ltrimstr("v") | split(".") | map(tonumber);
            ($base | parse) as $b
            | [.available_versions[].version
                | select(test("^v?[0-9]+\\.[0-9]+\\.[0-9]+$"))
                | {v: ., p: parse}
                | select(.p[0] == $b[0] and .p[1] <= $b[1] + $step)]
            | if length == 0 then empty else (max_by(.p) | .v) end'
}

function github_api() {
    local path="$1"
    local auth=()
    if [[ -n "${GITHUB_TOKEN:-}" ]]; then
        auth=(--header "Authorization: Bearer ${GITHUB_TOKEN}")
    fi
    curl "https://api.github.com/repos/${path}" \
        --request "GET" \
        --header "Accept: application/vnd.github.v3+json" \
        "${auth[@]}" \
        --silent
}

# Some repos tag without cutting GitHub releases, so the newest tag is the fallback.
function github_version() {
    local repo="$1"
    github_api "${repo}/releases/latest" | jq -er '.tag_name // empty' ||
        github_api "${repo}/tags" | jq -er '.[0].name // empty'
}

function value_on_main() {
    local key="$1"
    git show "origin/main:${VERSIONS_FILE}" |
        awk -v k="${key}:" '$1 == k && !found {print $2; found = 1}'
}

# Print the newest version, or fail when the lookup finds none.
function newest_version() {
    local key="$1" current="$2" datasource="$3" repo="$4" max_minor_step="$5"
    local base
    if [[ "${datasource}" == github ]]; then
        github_version "${repo}"
    elif [[ -n "${max_minor_step}" ]]; then
        # Step from main, so an unmerged bump is never stepped past.
        base=$(value_on_main "${key}") || base=""
        artifacthub_version_capped "${repo}" "${base:-${current}}" "${max_minor_step}"
    else
        artifacthub_version "${repo}"
    fi
}

# Succeed when alpha, beta or rc stands in the version as a word of its own,
# in any case, with no letter right before or after it.
function is_prerelease() {
    local version="${1,,}"
    [[ "${version}" =~ (^|[^a-z])(alpha|beta|rc)([^a-z]|$) ]]
}

# Succeed when version $1 sorts after version $2. A leading v is ignored.
function is_newer() {
    local a="${1#v}" b="${2#v}"
    [[ "${a}" != "${b}" && "$(printf '%s\n%s\n' "${a}" "${b}" | sort -V | tail -n 1)" == "${a}" ]]
}

# grep where no match is a normal answer. Any other failure is passed on.
function grep_or_none() {
    local status=0
    grep "$@" || status=$?
    ((status <= 1)) || return "${status}"
}

# Print "url tag-template" for every OCIRepository whose tag is set from the
# given versions.yaml key. ArtifactHub can list a chart version before the OCI
# registry that Flux pulls from has it, so the tag is checked there too.
function oci_sources() {
    local key="$1"
    local found file name template url
    local repositories=() tagged=() named=()

    found=$(grep_or_none -rl --include '*.yaml' '^kind: OCIRepository$' components "clusters/${CLUSTER}") || return
    [[ -n "${found}" ]] || return 0
    mapfile -t repositories <<<"${found}"

    found=$(grep_or_none -lE "^    tag: [A-Za-z0-9._-]*\\$\\{${key}\\}" "${repositories[@]}") || return
    [[ -n "${found}" ]] || return 0
    mapfile -t tagged <<<"${found}"

    for file in "${tagged[@]}"; do
        name=$(awk '/^  name:/ {print $2; exit}' "${file}")
        template=$(awk '/^    tag:/ {print $2; exit}' "${file}")
        # The url can sit in another file than the tag, under the same name.
        found=$(grep_or_none -lx "  name: ${name}" "${repositories[@]}") || return
        [[ -n "${found}" ]] || continue
        mapfile -t named <<<"${found}"
        url=$(awk '/^  url: oci:\/\// {print $2; exit}' "${named[@]}")
        if [[ -n "${url}" ]]; then
            echo "${url} ${template}"
        fi
    done
}

# Succeed when the tag exists in the OCI repository, pulling anonymously.
function oci_tag_exists() {
    local ref="${1#oci://}" tag="$2"
    local host="${ref%%/*}"
    local repo="${ref#*/}"
    local manifest="https://${host}/v2/${repo}/manifests/${tag}"
    local accept="application/vnd.oci.image.index.v1+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json"
    local challenge realm service token status
    local auth=()

    # Registries answer an anonymous pull with a bearer challenge that names
    # where to fetch a pull token.
    challenge=$(curl "${manifest}" --head --silent --header "Accept: ${accept}" |
        tr -d '\r' | grep -i '^www-authenticate: bearer') || challenge=""
    if [[ -n "${challenge}" ]]; then
        realm=$(sed -nE 's/.*realm="([^"]*)".*/\1/p' <<<"${challenge}")
        service=$(sed -nE 's/.*service="([^"]*)".*/\1/p' <<<"${challenge}")
        token=$(curl --url "${realm}" --get --silent \
            --data-urlencode "service=${service}" \
            --data-urlencode "scope=repository:${repo}:pull" |
            jq -er '.token // .access_token // empty') || return 1
        auth=(--header "Authorization: Bearer ${token}")
    fi

    status=$(curl "${manifest}" --head --silent --output /dev/null --write-out '%{http_code}' \
        --header "Accept: ${accept}" "${auth[@]}") || status=""
    [[ "${status}" == 200 ]]
}

# $4 is the output of oci_sources for the key.
function oci_tags_exist() {
    local key="$1" version="$2" package="$3" sources="$4"
    local url template tag
    local missing=false
    while read -r url template; do
        [[ -n "${url}" ]] || continue
        tag="${template//"\${${key}}"/${version}}"
        if ! oci_tag_exists "${url}" "${tag}"; then
            printf "Skipping %s %s - tag %s not found in %s\n" "${package}" "${version}" "${tag}" "${url}"
            missing=true
        fi
    done <<<"${sources}"
    [[ "${missing}" == false ]]
}

# Print "key value datasource repo max-minor-step" for a line with a lookup URL
# and fail for any other line. The datasource is github or artifacthub. Some
# GitHub org/repo pairs also name an unrelated ArtifactHub chart, so the URL
# host picks the datasource.
function parse_line() {
    local line="$1"
    local key value url datasource path owner max_minor_step=""
    local url_pattern='https://[^ >]+'

    [[ "${line}" =~ ^[[:blank:]]+([^[:space:]]+):[[:blank:]]+([^[:space:]]+)[[:space:]] ]] || return 1
    key="${BASH_REMATCH[1]}"
    value="${BASH_REMATCH[2]}"

    [[ "${line}" =~ ${url_pattern} ]] || return 1
    url="${BASH_REMATCH[0]}"
    if [[ "${url}" == *github.com* ]]; then
        datasource=github
    elif [[ "${url}" == *artifacthub.io* ]]; then
        datasource=artifacthub
    else
        return 1
    fi

    if [[ "${line}" =~ max-minor-step=([0-9]+) ]]; then
        max_minor_step="${BASH_REMATCH[1]}"
    fi

    path="${url%%/releases*}"
    owner="${path%/*}"
    printf '%s %s %s %s %s\n' "${key}" "${value}" "${datasource}" "${owner##*/}/${path##*/}" "${max_minor_step}"
}

# Replace the value of the key on one line and keep the blanks between them.
# Fail and leave the file alone when the line does not hold that key and
# value. Key, old and new are literal data to awk (index and substr, not a
# regex), so a version string can never act as a pattern.
function set_value() {
    local line_number="$1" key="$2" old="$3" new="$4"
    local tmp
    tmp=$(mktemp)
    if ! key="${key}:" old="${old}" new="${new}" ln="${line_number}" awk '
        NR==(ENVIRON["ln"]+0) {
            k=ENVIRON["key"]; o=ENVIRON["old"]; n=ENVIRON["new"]
            i=index($0, k)
            if (i>0) {
                rest=substr($0, i+length(k))
                blanks=match(rest, /^[ \t]+/) ? RLENGTH : 0
                if (blanks>0 && substr(rest, blanks+1, length(o))==o) {
                    $0=substr($0, 1, i-1) k substr(rest, 1, blanks) n substr(rest, blanks+1+length(o))
                    replaced=1
                }
            }
        }
        { print }
        END { exit !replaced }
    ' "${VERSIONS_FILE}" >"${tmp}"; then
        rm -f "${tmp}"
        return 1
    fi
    mv "${tmp}" "${VERSIONS_FILE}"
}

function commit_bump() {
    local package="$1" old="$2" new="$3"
    git add "${VERSIONS_FILE}"
    git commit -m "chore(${CLUSTER}): update ${package} from ${old} to ${new}"
}

function bump_line() {
    local line_number="$1" line="$2"
    local key current datasource repo max_minor_step package newest sources

    read -r key current datasource repo max_minor_step < <(parse_line "${line}") || return 0
    package="${repo##*/}"

    if ! newest=$(newest_version "${key}" "${current}" "${datasource}" "${repo}" "${max_minor_step}"); then
        echo "Version for ${package} not found. ${current}"
        return 0
    fi

    if is_prerelease "${newest}"; then
        printf "Skipping %s for %s - Current %s\n" "${newest}" "${package}" "${current}"
        return 0
    fi

    # The value is written to the file, so only a plain tag is accepted.
    if ! [[ "${newest}" =~ ^[A-Za-z0-9][A-Za-z0-9._/+-]*$ ]]; then
        printf "Skipping %s - unexpected version string: %s\n" "${package}" "${newest}"
        return 0
    fi

    # ArtifactHub and GitHub can still report an older version for a while
    # after a release, so a lookup only ever moves a version forward.
    if ! is_newer "${newest}" "${current}"; then
        printf "No new version available for %s - Current %s, found %s\n" "${package}" "${current}" "${newest}"
        return 0
    fi

    sources=$(oci_sources "${key}")
    if ! oci_tags_exist "${key}" "${newest}" "${package}" "${sources}"; then
        return 0
    fi

    if ! set_value "${line_number}" "${key}" "${current}" "${newest}"; then
        printf "Skipping %s %s - could not rewrite %s in %s\n" "${package}" "${newest}" "${key}" "${VERSIONS_FILE}"
        return 0
    fi
    printf "New version for %s available: %s -> %s\n" "${package}" "${current}" "${newest}"
    commit_bump "${package}" "${current}" "${newest}"
    changed=true
}

function checkout_pr_branch() {
    git fetch
    if git show-ref --verify --quiet "refs/remotes/origin/${PR_BRANCH}"; then
        git checkout -b "${PR_BRANCH}" --track "origin/${PR_BRANCH}"
    else
        git checkout -b "${PR_BRANCH}"
    fi
}

function main() {
    local lines i

    cd "${GITHUB_WORKSPACE}"
    git config user.name 'github-actions[bot]'
    git config user.email '41898282+github-actions[bot]@users.noreply.github.com'
    checkout_pr_branch

    mapfile -t lines <"${VERSIONS_FILE}"
    for i in "${!lines[@]}"; do
        bump_line "$((i + 1))" "${lines[i]}"
    done

    if [[ "${changed}" == true ]]; then
        git push --set-upstream origin "${PR_BRANCH}"
    fi
    echo "changed=${changed}" >>"${GITHUB_OUTPUT}"
}

main
