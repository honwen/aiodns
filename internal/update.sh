#!/usr/bin/env bash
#
# update.sh syncs the vendored internal packages with the upstream
# AdguardTeam/dnsproxy module and bumps the dependency in go.mod.
#
# Usage:
#
#	./internal/update.sh [version]
#
# version is a dnsproxy release like "v0.83.1" (the leading "v" may be
# omitted).  If unset, the latest release is resolved from the Go module
# proxy.
#
# The sync policy (see internal/README.md):
#
#   - internal/dnsmsg, internal/middleware, internal/netutil are VERBATIM
#     copies of the same-named upstream internal packages (only the files
#     listed in SYNC_FILES below).  They are overwritten mechanically.
#   - internal/cmd is an ADAPTED fork (exported Configuration/RunProxy,
#     const.go, fewer options) and is NOT overwritten.  When upstream
#     changes it, the script prints the upstream diff as a porting guide
#     and lets the build check decide whether manual work is needed.
#
set -euo pipefail

# cd to the repository root (the parent of this script's directory).
cd "$(dirname "$0")/.."

# Update this module independently of any enclosing Go workspace.
export GOWORK=off
readonly MODULE='github.com/AdguardTeam/dnsproxy'

# SYNC_FILES lists the files mirrored verbatim from the upstream module.
readonly -a SYNC_FILES=(
	internal/dnsmsg/constructor.go
	internal/middleware/constructor.go
	internal/middleware/hosts.go
	internal/middleware/ipv6halt.go
	internal/middleware/middleware.go
	internal/netutil/netutil.go
	internal/netutil/paths.go
	internal/netutil/paths_unix.go
	internal/netutil/paths_windows.go
)

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!!\033[0m %s\n' "$*" >&2; }
die() {
	printf '\033[1;31m***\033[0m %s\n' "$*" >&2
	exit 1
}

# mod_dir prints the local module cache directory of $MODULE at version $1,
# downloading it if necessary.
#
# go list -m fills in .Dir only for modules already extracted into the cache;
# for any other version it prints nothing and still exits 0, so download
# first (a no-op when the module is already cached).
mod_dir() {
	local ver="$1"
	local dir

	go mod download "${MODULE}@${ver}" \
		|| return 1

	dir="$(go list -mod=readonly -m -f '{{.Dir}}' "${MODULE}@${ver}")" \
		|| return 1
	[[ -d $dir ]] || return 1

	printf '%s\n' "$dir"
}

# latest_version prints the latest release version of $MODULE, honouring the
# module proxy configuration (GOPROXY) of the environment.
latest_version() {
	go list -mod=readonly -m -f '{{.Version}}' "${MODULE}@latest"
}

current_version() {
	go list -mod=readonly -m -f '{{if not .Replace}}{{.Version}}{{end}}' "$MODULE"
}

# An exclusive backup directory doubles as a lock.  Save the working files,
# including uncommitted edits, since go get and tidy can change both mod files.
readonly backup=.dnsproxy-update
readonly -a managed=(go.mod go.sum internal/cmd/const.go internal/README.md "${SYNC_FILES[@]}")
restore=false

cleanup() {
	local status=$? f failed=false
	trap - EXIT
	trap '' HUP INT TERM
	if [[ $restore == true ]]; then
		warn "update failed, restoring original files"
		for f in "${managed[@]}"; do
			if [[ -f $backup/$f ]]; then
				mv -f "$backup/$f" "$f" || failed=true
			else
				rm -f "$f" || failed=true
			fi
		done
		if [[ $failed == true ]]; then
			die "restore incomplete, remaining backups are in $backup"
		fi
	fi
	rm -rf "$backup"
	exit "$status"
}

[[ $# -le 1 ]] || die "usage: $0 [version]"
new_ver="${1:-}"
if (( $# == 0 )); then
	log "resolving latest ${MODULE} version from the module proxy"
	new_ver="$(latest_version)" || die "cannot resolve latest version; pass it explicitly"
	[[ -n $new_ver ]] || die "cannot resolve latest version; pass it explicitly"
fi
[[ $new_ver == v* ]] || new_ver="v${new_ver}"
[[ $new_ver =~ ^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]] \
	|| die "invalid dnsproxy release: $new_ver (expected vX.Y.Z)"

mkdir -m 700 "$backup" || die "check for a running update or leftover backups in $backup"
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
for f in "${managed[@]}"; do
	[[ ! -L $f && ( ! -e $f || -f $f ) ]] || die "expected a regular file: $f"
	if [[ -f $f ]]; then
		mkdir -p "$backup/$(dirname "$f")"
		cp -p "$f" "$backup/$f"
	fi
done
restore=true

old_ver="$(current_version)"
[[ -n $old_ver ]] || die "cannot sync a replaced $MODULE dependency"

log "current: ${old_ver}  target: ${new_ver}"
if [[ $old_ver == "$new_ver" ]]; then
	log "already at ${new_ver}; re-syncing files anyway"
fi

new_dir="$(mod_dir "$new_ver")" || die "cannot resolve ${MODULE}@${new_ver}"
log "upstream source: ${new_dir}"

# 1. Mirror the verbatim file set.
for f in "${SYNC_FILES[@]}"; do
	[[ -f $new_dir/$f ]] || die "upstream file missing: ${f} (update SYNC_FILES)"
done
for f in "${SYNC_FILES[@]}"; do
	mkdir -p "$(dirname "$f")"
	sed 's|github\.com/AdguardTeam/dnsproxy/internal/|github.com/honwen/aiodns/internal/|g' \
		"$new_dir/$f" > "$f"
	if ! cmp -s "$new_dir/$f" "$f"; then
		warn "rewrote internal imports in ${f}, verify the result"
	fi
done
log "synced ${#SYNC_FILES[@]} files"

# 2. Stamp the tracked upstream version.
# Read from the snapshots so these edits work with both BSD and GNU sed.
sed -E "s/^([[:space:]]*Version = )\"[^\"]*\"/\1\"${new_ver}\"/" \
	"$backup/internal/cmd/const.go" > internal/cmd/const.go
grep -Fq "Version = \"${new_ver}\"" internal/cmd/const.go \
	|| die "failed to stamp version into internal/cmd/const.go"

sed -E -e "s,dnsproxy/(tree|blob)/[^/]*/internal,dnsproxy/tree/${new_ver}/internal," \
	-e "s|^(\./internal/update\.sh )v[^[:space:]]+|\1${new_ver}|" \
	"$backup/internal/README.md" > internal/README.md
if ! grep -Fq "dnsproxy/tree/${new_ver}/internal" internal/README.md ||
	! grep -Fxq "./internal/update.sh ${new_ver}" internal/README.md; then
	die "failed to stamp version into internal/README.md"
fi

# 3. Bump the dependency and tidy.
log "go get ${MODULE}@${new_ver}"
go get "${MODULE}@${new_ver}"
go mod tidy
actual_ver="$(current_version)"
[[ $actual_ver == "$new_ver" ]] || die "expected ${MODULE}@${new_ver}, got ${actual_ver}"

# 4. Verify.  On failure, print the upstream changes in the adapted
#    internal/cmd package as a porting guide.
if ! go build -mod=readonly ./...; then
	warn "build broken after upgrade to ${new_ver}!"
	if [[ $old_ver != "$new_ver" ]] && old_dir="$(mod_dir "$old_ver")"; then
		warn "internal/cmd is an adapted fork; upstream changes since ${old_ver}:"
		diff -ru "${old_dir}/internal/cmd" "${new_dir}/internal/cmd" || true
	fi
	die "check the adapted internal/cmd package, then re-run the update"
fi
go vet -mod=readonly ./...
go test -mod=readonly ./...
goroot="$(go env GOROOT)"
unformatted="$("$goroot/bin/gofmt" -l ./*.go internal)" || die "gofmt failed"
[[ -z $unformatted ]] || die "gofmt issues found: $unformatted"
log "build, vet, test, gofmt: OK"

# 5. FYI: upstream changes in the adapted package (may contain optional
#    features worth porting).  Note that diff exits 1 on differences, so it
#    must stay in an if condition to survive "set -e".
if [[ $old_ver != "$new_ver" ]] && old_dir="$(mod_dir "$old_ver")"; then
	if ! diff -rq "${old_dir}/internal/cmd" "${new_dir}/internal/cmd" >/dev/null 2>&1; then
		log "upstream internal/cmd changed ${old_ver} -> ${new_ver};"
		log "review with:  diff -ru '${old_dir}/internal/cmd' '${new_dir}/internal/cmd'"
	fi
fi

# 6. Remind about the Docker base image if the go directive moved.
go_ver="$(sed -nE 's/^go ([0-9]+\.[0-9]+).*/\1/p' go.mod)"
if ! grep -Fq "FROM golang:${go_ver} " Dockerfile; then
	warn "check 'FROM golang:${go_ver}' in Dockerfile"
fi
if [[ -d vendor ]]; then
	warn "run 'go mod vendor' to refresh the local vendor directory"
fi
restore=false
log "done: ${MODULE} ${old_ver} -> ${new_ver}"
