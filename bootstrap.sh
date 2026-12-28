#!/usr/bin/env bash
#
# Ventulus first-install bootstrap (DEC-248).
#
# Does the three things the README asks you to do by hand — trust the signing
# key, add the [ventulus] repository, install — plus the one step people
# forget afterwards: starting the daemon. Without that last step the packages
# install cleanly and the GUI opens to a "disconnected" screen, which reads as a
# broken install.
#
# The install is a FULL system upgrade (`-Syuw` then `-Su`), never a targeted
# install onto un-upgraded databases, which Arch does not support. That step is
# interactive on purpose: it may upgrade much more than Ventulus, so pacman
# shows the transaction and you confirm it once. The script is therefore not
# suitable for unattended use.
#
# SAFE TO RE-RUN. Every step checks its own end state first, so a run that died
# halfway (dropped network, cancelled sudo) can simply be run again. In
# particular it will not append a second [ventulus] block to pacman.conf —
# the copy-pasteable `tee -a` in the old README did exactly that on a re-run.
#
# CHECKS THE MACHINE FIRST. Step 0 prints what it detected — distribution,
# architecture, init system, pacman — and stops, having changed nothing, on a
# machine the packages cannot work on: a distribution not built on Arch (Debian,
# Ubuntu and Fedora are pointed at their APT and DNF repositories), Manjaro,
# a CPU other than x86_64, a system not booted with systemd, or one missing
# pacman (or sudo, when not run as root). A refusal exits
# with status 3, so a caller can tell it from a step that failed (status 1).
#
# Verify this script before running it — see README.md § Install.

set -euo pipefail

REPO_NAME='ventulus'
KEY_FPR='4AAD6D2DE40D0D10773BF770BC27C5EB2831FCDA'
SERVER_URL='https://github.com/Plan-B-Development/pacman-repo/releases/download/repo'
PACMAN_CONF='/etc/pacman.conf'
PROJECTS=(ventulusd ventulus)

# The public signing key, carried here rather than downloaded, so that a failed
# request cannot stop an install (GitHub's file server answers 503 now and then).
# Step 1 still checks its fingerprint against KEY_FPR before trusting it. An exact
# copy of keys/ventulus.gpg: verify.yml's `fingerprint` job compares the two.
signing_key() {
    cat <<'KEY'
-----BEGIN PGP PUBLIC KEY BLOCK-----

mDMEanFjTRYJKwYBBAHaRw8BAQdAa19aVgz7nq3r96bPgueNf+qcbAPWbsFFROxF
rX6CdH+0JFBsYW5CRGV2ZWxvcG1lbnQgPGNob21lb3BAZ21haWwuY29tPoiWBBMW
CgA+FiEESq1tLeQNDRB3O/dwvCfF6ygx/NoFAmpxY00CGwMFCQPCZwAFCwkIBwIG
FQoJCAsCBBYCAwECHgECF4AACgkQvCfF6ygx/NoKDAD8CvvdaGVqdb3sJhMU1wCm
+EutZXTUiv9NvrTLKFLWHQsBAPp3oASn6tu61Uoq/86gTLojkzAdoumGvvYu4f11
1MkIuDgEanFjTRIKKwYBBAGXVQEFAQEHQK7Gfl5NOBBjVuzzEnLjCKoiyUylqB09
hNQ7IGXG0C59AwEIB4h+BBgWCgAmFiEESq1tLeQNDRB3O/dwvCfF6ygx/NoFAmpx
Y00CGwwFCQPCZwAACgkQvCfF6ygx/Nr5yAD/Un0Z4WS49cUUgW3X7wElcVE2HiUw
WP17KqLUA8dLpuUA/jcq4NvGNtdV7YNaDGwMqe9nrFZki4U7u0SAwSZ1LrsL
=kO5l
-----END PGP PUBLIC KEY BLOCK-----
KEY
}

if [ "$(id -u)" -eq 0 ]; then
    SUDO=''
else
    SUDO='sudo'
fi

say()  { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
note() { printf '    %s\n' "$*"; }
die()  { printf '\n\033[1;31m==> %s\033[0m\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# 0. Check this machine can take the packages
# ---------------------------------------------------------------------------
# Runs before anything is downloaded or changed, so a refusal leaves the system
# exactly as it was. Without it, a Debian or Fedora user got as far as
# `pacman-key: command not found`, and a Manjaro user got a GUI package
# installed into a Python version their system may not have yet.
say "Checking this machine"

os_release=''
for f in /etc/os-release /usr/lib/os-release; do
    if [ -r "$f" ]; then
        os_release="$f"
        break
    fi
done

os_field() {
    # Print one os-release field with its quotes removed. The file is parsed,
    # never sourced: sourcing it would run its contents as code, as root.
    [ -n "$os_release" ] || return 0
    awk -v key="$1" -v q="'" '
        index($0, key "=") == 1 {
            v = substr($0, length(key) + 2)
            gsub("^[\"" q "]|[\"" q "]$", "", v)
            print v
            exit
        }
    ' "$os_release"
}

os_id="$(os_field ID)"
os_like="$(os_field ID_LIKE)"
os_name="$(os_field PRETTY_NAME)"
os_name="${os_name:-${os_id:-unknown (no os-release file)}}"
machine="$(uname -m)"
pacman_bin="$(command -v pacman || true)"
# /run/systemd/system exists only when systemd is PID 1 — the test sd_booted(3)
# itself uses. Having the systemctl binary is not enough: a container or a
# chroot has it too, and `systemctl enable --now` would not start anything.
if [ -d /run/systemd/system ]; then
    init='systemd'
else
    init="not systemd (PID 1 is $(cat /proc/1/comm 2>/dev/null || echo unknown))"
fi

note "distribution:  $os_name (ID=${os_id:-none}${os_like:+, ID_LIKE=$os_like})"
note "architecture:  $machine"
note "init system:   $init"
note "pacman:        ${pacman_bin:-not found}"

# Word match against ID and ID_LIKE together: Arch itself has no ID_LIKE, and
# its derivatives normally carry ID_LIKE=arch. The derivatives named in the
# docs are also accepted by ID alone, because some releases (Garuda's, by its
# own forum) have shipped an os-release with no ID_LIKE line at all.
family=" $os_id $os_like "

refuse() {
    printf '\n\033[1;31m==> %s\033[0m\n' "$1" >&2
    shift
    printf '    %s\n' "$@" >&2
    printf '\n    Nothing was changed.\n' >&2
    exit 3
}

case "$family" in
    *" manjaro "*)
        refuse "Manjaro is not supported." \
            "Manjaro holds packages back behind Arch, and the Ventulus packages" \
            "are built against current Arch. The GUI installs into the Python" \
            "version Arch ships, so whenever Manjaro's Python is a different" \
            "version the GUI cannot start." ;;
    *" arch "*|*" cachyos "*|*" endeavouros "*|*" garuda "*)
        ;;
    *" debian "*|*" ubuntu "*)
        refuse "bootstrap.sh is for Arch Linux. On $os_name, use the APT repository." \
            "Debian 13 and Ubuntu 26.04 LTS install Ventulus from its signed APT" \
            "repository; the steps are at" \
            "https://github.com/Plan-B-Development/pacman-repo#debian-and-ubuntu" \
            "Older releases are not supported: Debian 12, and Ubuntu 24.04 with the" \
            "distributions built on it (Linux Mint 22, Pop!_OS 24.04), lack PySide6" \
            "or a recent enough numpy or pyqtgraph." ;;
    *)
        # Fedora by ID only: RHEL, AlmaLinux and Rocky carry ID_LIKE=fedora but
        # lack the packages the GUI needs.
        if [ "$os_id" = fedora ]; then
            refuse "bootstrap.sh is for Arch Linux. On $os_name, use the DNF repository." \
                "Fedora 44 and 45 install Ventulus from its signed DNF repository; the steps" \
                "are at https://github.com/Plan-B-Development/pacman-repo#fedora"
        fi
        refuse "$os_name is not supported." \
            "Ventulus is packaged for Arch Linux and the distributions built on it" \
            "(such as CachyOS, EndeavourOS and Garuda), Debian 13, Ubuntu 26.04 LTS" \
            "and Fedora 44 and 45: https://github.com/Plan-B-Development/pacman-repo" \
            "The source is at https://github.com/Plan-B-Development/ventulusd and" \
            "https://github.com/Plan-B-Development/ventulus; building it yourself" \
            "on another distribution is possible but unsupported." ;;
esac

problems=()
[ "$machine" = 'x86_64' ] \
    || problems+=("The daemon is built for x86_64 only, and this machine is $machine.")
[ "$init" = 'systemd' ] \
    || problems+=("The daemon runs as a systemd service, and this system was not booted with systemd.")
[ -n "$pacman_bin" ] \
    || problems+=("pacman was not found.")
if [ -n "$SUDO" ] && ! command -v sudo >/dev/null 2>&1; then
    problems+=("sudo was not found. Install it, or run this script as root.")
fi
if [ "${#problems[@]}" -gt 0 ]; then
    refuse "This machine cannot run the Ventulus packages." "${problems[@]}"
fi
note "supported — continuing"

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

# ---------------------------------------------------------------------------
# 1. Trust the signing key
# ---------------------------------------------------------------------------
# The fingerprint is checked BEFORE the key is added, never after. `pacman-key
# --add` imports whatever bytes it is handed; with SigLevel = Required the
# imported key then decides what pacman will silently install on every -Syu. A
# wrong key at this step is the whole ballgame, so the check fails closed.
say "Trusting the repository signing key"

if $SUDO pacman-key --list-keys "$KEY_FPR" >/dev/null 2>&1; then
    note "already in the pacman keyring — nothing to do"
else
    signing_key > "$WORKDIR/${REPO_NAME}.gpg"

    # Read the fingerprint out of the key file without importing it
    # anywhere. --with-colons gives a stable machine-readable field; the "fpr"
    # record's 10th field is the full fingerprint.
    got="$(gpg --batch --with-colons --import-options show-only --import \
             "$WORKDIR/${REPO_NAME}.gpg" 2>/dev/null \
           | awk -F: '/^fpr:/ {print $10; exit}')"

    [ -n "$got" ] || die "could not read a fingerprint from the signing key in this script"

    if [ "$got" != "$KEY_FPR" ]; then
        die "SIGNING KEY FINGERPRINT MISMATCH — refusing to trust it.
    expected: $KEY_FPR
    got:      $got
Do not proceed. Report this at
https://github.com/Plan-B-Development/pacman-repo/issues"
    fi
    note "fingerprint verified: $KEY_FPR"

    $SUDO pacman-key --add "$WORKDIR/${REPO_NAME}.gpg"
    # Local signature is what actually makes pacman trust it. If a run is
    # interrupted between --add and --lsign-key the key is present but
    # untrusted, and this step will be skipped on the next run — the sync in
    # step 3 then fails with pacman's own "unknown trust" error. Recover with
    # `sudo pacman-key --delete $KEY_FPR` and re-run.
    $SUDO pacman-key --lsign-key "$KEY_FPR"
    note "key added and locally signed"
fi

# ---------------------------------------------------------------------------
# 2. Add the [ventulus] repository
# ---------------------------------------------------------------------------
say "Configuring $PACMAN_CONF"

desired_block="
[$REPO_NAME]
SigLevel = Required
Server = $SERVER_URL"

section_field() {
    # Print one field from inside the [ventulus] section, ignoring the same
    # key if it appears under any other repository.
    awk -v key="$1" '
        /^\[/                { in_section = ($0 == "['"$REPO_NAME"']") ; next }
        !in_section          { next }
        $0 ~ "^[[:space:]]*" key "[[:space:]]*=" {
            sub(/^[^=]*=[[:space:]]*/, "")
            print
            exit
        }
    ' "$PACMAN_CONF"
}

if grep -q "^\[$REPO_NAME\]" "$PACMAN_CONF"; then
    if [ "$(section_field Server)" = "$SERVER_URL" ] \
    && [ "$(section_field SigLevel)" = "Required" ]; then
        note "[$REPO_NAME] already configured correctly — leaving it alone"
    else
        note "[$REPO_NAME] exists but does not match — rewriting it"
        $SUDO cp "$PACMAN_CONF" "${PACMAN_CONF}.ventulus.bak"
        note "previous file saved as ${PACMAN_CONF}.ventulus.bak"

        # Drop the existing section: skip from its header up to the next
        # section header (which is itself kept) or end of file.
        awk -v name="[$REPO_NAME]" '
            $0 == name { skip = 1; next }
            /^\[/      { skip = 0 }
            !skip
        ' "$PACMAN_CONF" > "$WORKDIR/pacman.conf"

        printf '%s\n' "$desired_block" >> "$WORKDIR/pacman.conf"
        $SUDO cp "$WORKDIR/pacman.conf" "$PACMAN_CONF"
        note "[$REPO_NAME] updated"
    fi
else
    $SUDO cp "$PACMAN_CONF" "${PACMAN_CONF}.ventulus.bak"
    note "previous file saved as ${PACMAN_CONF}.ventulus.bak"
    printf '%s\n' "$desired_block" | $SUDO tee -a "$PACMAN_CONF" >/dev/null
    note "[$REPO_NAME] added"
fi

# ---------------------------------------------------------------------------
# 3. Sync, verify provenance, install
# ---------------------------------------------------------------------------
# FULL UPGRADE, NEVER A PARTIAL ONE.
#
# `pacman -Sy` followed by `pacman -S <pkg>` is the classic Arch partial-upgrade
# footgun: it refreshes the databases and then installs a package built against
# whatever is current, onto a system that has not been upgraded to match. Arch
# supports no such state, and the result is missing-library breakage that can
# take out unrelated software.
#
# So the refresh and the download are one `-Syuw` (sync, sysupgrade,
# download-only): it resolves the whole upgrade plus our target and fetches all
# of it without installing anything. That leaves the packages in the cache to be
# checked before they are applied, without ever having touched the system.
say "Refreshing databases and downloading (full system upgrade)"
$SUDO pacman -Syuw --noconfirm ventulus

# Sigstore build provenance is an EXTRA check on top of the GPG signature pacman
# already enforces. It proves the bytes came from the source project's release
# workflow, not merely that this repository signed them. It needs `gh`, and an
# authenticated one, which a fresh machine usually has neither of — so its
# absence is reported and skipped rather than treated as a failure.
say "Verifying build provenance"
if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
    for project in "${PROJECTS[@]}"; do
        # Newest cached file for this project. Imprecise if several versions are
        # cached, which is why a mismatch is reported rather than fatal.
        pkg="$(ls -t /var/cache/pacman/pkg/"${project}"-[0-9]*.pkg.tar.zst 2>/dev/null | head -1 || true)"
        if [ -z "$pkg" ]; then
            note "$project: no cached package found — skipping"
            continue
        fi
        if gh attestation verify "$pkg" \
              --repo "Plan-B-Development/${project}" \
              --signer-workflow "Plan-B-Development/${project}/.github/workflows/release.yml" \
              >/dev/null 2>&1; then
            note "$project: provenance verified"
        else
            note "$project: provenance could NOT be verified for $(basename "$pkg")"
            note "  the package is still GPG-signed and pacman will enforce that."
            note "  to inspect: gh attestation verify $pkg --repo Plan-B-Development/${project}"
        fi
    done
else
    note "gh is not installed or not authenticated — skipping this optional check."
    note "packages are still signature-checked by pacman (SigLevel = Required)."
fi

# `-Su` (no `-y`: the databases were refreshed moments ago) applies the same full
# upgrade that was just downloaded, with our target in the SAME transaction — so
# there is no window in which Ventulus is installed against an un-upgraded
# system. Everything needed is already cached, so this does not re-download.
#
# Deliberately INTERACTIVE. This is the only step that changes the system, it may
# upgrade far more than Ventulus, and the user should see that transaction and
# agree to it. That makes the script unsuitable for unattended use, which is the
# intended trade.
say "Installing"
note "pacman will list the full transaction and ask you to confirm it."
$SUDO pacman -Su --needed ventulus

# ---------------------------------------------------------------------------
# 4. Start the daemon
# ---------------------------------------------------------------------------
# The GUI talks to the daemon over a Unix socket and does nothing useful without
# it. Skipping this is the single most common "it installed but does not work".
say "Enabling the daemon"
if systemctl is-enabled --quiet ventulusd 2>/dev/null \
&& systemctl is-active --quiet ventulusd 2>/dev/null; then
    note "ventulusd is already enabled and running"
else
    $SUDO systemctl enable --now ventulusd
    note "ventulusd enabled and started"
fi

say "Done"
note "Launch the GUI with:  ventulus"
note "Try it without hardware:  ventulus --demo"
note "Upgrades from now on:  sudo pacman -Syu"
