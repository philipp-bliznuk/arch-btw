#!/usr/bin/env bash
#
# Arch Linux - post-install (first boot). Run as your user from TTY2 (Ctrl-Alt-F2):
#   ~/projects/dotfiles/post-install.sh
#
# TTY1 runs `exec sway` once the dotfiles are linked; TTY2 stays a plain shell.
# Resumable: markers under ~/.local/state/arch-btw/done/<step>. A step that
# has to leave something open (a skipped stick, keys not enrolled) writes
# ~/.local/state/arch-btw/todo/<step> instead and runs again next time.
#
# Flags:  --list          step status, with what open steps left
#         --redo <step>   re-run one step
# Debug:  DEBUG=1 post-install.sh

set -Eeuo pipefail

DOTFILES="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly DOTFILES
readonly XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
readonly STATE_DIR="$HOME/.local/state/arch-btw"
readonly DONE_DIR="$STATE_DIR/done"
readonly TODO_DIR="$STATE_DIR/todo"
readonly LOG_FILE="$STATE_DIR/post-install.log"
readonly REPO_SSH="git@pb:philipp-bliznuk/arch-btw.git"
readonly OPENCODE_REPO="git@pb:philipp-bliznuk/opencode-python.git"
readonly VENTOY_VERSION="1.1.18" # README, Recovery stick: the version tested there
readonly VENTOY_SHA256="d86ff9de63d94c8b8f1f6b14d23c55af4b88e8207bf2893890892a6a97b1ad54"

readonly STEPS=(
	"bootloader:step_bootloader"
	"network:step_network"
	"nm_connectivity:step_nm_connectivity"
	"snapper:step_snapper"
	"luks_header:step_luks_header"
	"pacman_hooks:step_pacman_hooks"
	"gpu_helper:step_gpu_helper"
	"battery_limit:step_battery_limit"
	"yubikey_pam:step_yubikey_pam"
	"lock_pam:step_lock_pam"
	"lid:step_lid"
	"aur_helper:step_aur_helper"
	"librewolf:step_librewolf"
	"firecfg:step_firecfg"
	"webapps:step_webapps"
	"1password:step_1password"
	"dotfiles:step_dotfiles"
	"theme:step_theme"
	"keys:step_keys"
	"opencode:step_opencode"
	"smb:step_smb"
	"ventoy:step_ventoy"
)

# --- helpers ---------------------------------------------------------------

_c() { printf '%s' "$(tput setaf "$1" 2>/dev/null || true)"; }
_r() { printf '%s' "$(tput sgr0 2>/dev/null || true)"; }
info() { printf '%s==>%s %s\n' "$(_c 4)" "$(_r)" "$*"; }
success() { printf '%s==>%s %s\n' "$(_c 2)" "$(_r)" "$*"; }
warn() { printf '%s==>%s %s\n' "$(_c 3)" "$(_r)" "$*" >&2; }
err() { printf '%s==>%s %s\n' "$(_c 1)" "$(_r)" "$*" >&2; }
banner() { printf '\n%s### %s%s\n' "$(_c 6)" "$*" "$(_r)"; }

pause() {
	local msg="${1:-Press Enter to continue}"
	printf '%s>>>%s %s' "$(_c 5)" "$(_r)" "$msg" >/dev/tty
	read -r </dev/tty
}

confirm() {
	local ans
	printf '%s>>>%s %s [y/N] ' "$(_c 5)" "$(_r)" "$1" >/dev/tty
	read -r ans </dev/tty
	[[ "$ans" == [yY] ]]
}

# _ask VAR "Prompt" [default]: Enter keeps the default; without one, asks again.
_ask() {
	local -n _var="$1"
	local _ans=""
	while [[ -z "$_ans" ]]; do
		printf '%s>>>%s %s%s: ' "$(_c 5)" "$(_r)" "$2" "${3:+ [$3]}" >/dev/tty
		read -r _ans </dev/tty
		_ans="${_ans:-${3:-}}"
	done
	_var="$_ans"
}

# mount_usb PURPOSE [NEED]: echoes the mountpoint; returns 1 on skip, 2 when
# the mount fails. NEED is a path the stick has to hold: a stick without it is
# unmounted and the list comes back. Callers run it inside $(...) on the left
# of ||, where set -e is off, so every command that matters carries its own
# || return. Prompts and messages go to /dev/tty: through run_step's tee they
# could land after the next prompt.
USB_MNT="/mnt/usb"
mount_usb() {
	local purpose="$1" need="${2:-}" part
	printf '%s>>>%s Insert the USB stick for %s\n' "$(_c 5)" "$(_r)" "$purpose" >/dev/tty
	while :; do
		part="$(_usb_pick)" || return 1
		_usb_mount "$part" || return 2
		if [[ -z "$need" || -e "$USB_MNT/$need" ]]; then
			printf '%s\n' "$USB_MNT"
			return 0
		fi
		warn "$part has no $need - not the stick for this, pick another." 2>/dev/tty
		sudo umount "$USB_MNT" || return 2
	done
}

# Echoes the partition picked by number or path from a list made fresh each
# round (_usb_list, or the lister named), so a stick plugged in after the
# prompt shows up on Enter; returns 1 on "s". Listed ones only: a typo like
# /dev/sda1 must not mount the system's own ESP.
_usb_pick() {
	local lister="${1:-_usb_list}" ans p offered=()
	while :; do
		mapfile -t offered < <("$lister")
		printf 'Number or path (Enter rescans, s skips): ' >/dev/tty
		read -r ans </dev/tty || return 1
		case "$ans" in
		s) return 1 ;;
		"" | r) continue ;;
		esac
		if [[ "$ans" =~ ^[1-9][0-9]?$ ]] && ((ans <= ${#offered[@]})); then
			printf '%s\n' "${offered[ans - 1]}"
			return 0
		fi
		for p in "${offered[@]}"; do
			if [[ "$ans" == "$p" ]]; then
				printf '%s\n' "$p"
				return 0
			fi
		done
		printf 'Not one of the partitions listed: %s\n' "$ans" >/dev/tty
	done
}

# Prints the removable partitions that carry a filesystem, numbered, to the
# terminal and their paths to stdout. Ventoy's VTOYEFI is left out: files
# have no business on the signed boot partition.
_usb_list() {
	local line NAME SIZE FSTYPE LABEL HOTPLUG TYPE PKNAME model n=0
	udevadm settle -t 3 || true
	printf 'Removable partitions:\n' >/dev/tty
	while IFS= read -r line; do
		eval "$line" # lsblk -P: shell-quoted key="value" pairs
		[[ "$HOTPLUG" == 1 && "$TYPE" == part && -n "$FSTYPE" && "$LABEL" != VTOYEFI ]] || continue
		model="$(lsblk -dno VENDOR,MODEL "$PKNAME" | tr -s ' ')"
		printf '  %d) %s  %s  %s  %s  %s\n' $((++n)) "$NAME" "$SIZE" "$FSTYPE" "$LABEL" "$model" >/dev/tty
		printf '%s\n' "$NAME"
	done < <(lsblk -Ppo NAME,SIZE,FSTYPE,LABEL,HOTPLUG,TYPE,PKNAME)
	((n)) || printf '  (none found)\n' >/dev/tty
}

# Mounts the partition at USB_MNT, owned by the user for FAT/exFAT. A run
# that died with the stick mounted leaves it so; the stale mount goes first.
_usb_mount() {
	local part="$1" fstype opts=nosuid,nodev,noexec
	sudo mkdir -p "$USB_MNT" || return
	! mountpoint -q "$USB_MNT" || sudo umount "$USB_MNT" || return
	fstype="$(lsblk -no FSTYPE "$part")" || return
	case "$fstype" in
	vfat | exfat) sudo mount -o "$opts,uid=$(id -u),gid=$(id -g)" "$part" "$USB_MNT" ;;
	*)
		warn "$fstype stick - files may be unreadable as $USER; prefer FAT/exFAT." 2>/dev/tty
		sudo mount -o "$opts" "$part" "$USB_MNT"
		;;
	esac
}

umount_usb() {
	sync
	if sudo umount "$USB_MNT"; then
		success "USB unmounted - safe to remove."
	else
		warn "USB still mounted at $USB_MNT - sudo umount $USB_MNT before pulling the stick."
	fi
}

is_done() { [[ -f "$DONE_DIR/$1" ]]; }
mark_done() { touch "$DONE_DIR/$1"; }

# For what a step has to leave open (a skipped stick, keys not enrolled, no
# ESP): warns, appends the reason to todo/<step> and returns 0, so the
# run goes on while the step stays open: not marked done, taken again by the
# next run, named by --list and the closing banner. Not an exit code: main
# runs under set -e and the ERR trap, any non-zero status ends the run.
todo() {
	warn "$*"
	printf '%s\n' "$*" >>"$TODO_DIR/$CURRENT_STEP"
}

finish_step() {
	if [[ -e "$TODO_DIR/$1" ]]; then
		warn "$1 left open: the next post-install.sh run takes it again (or --redo $1)."
	else
		mark_done "$1"
	fi
}

_todo_reasons() {
	if [[ -e "$TODO_DIR/$1" ]]; then sed 's/^/      /' "$TODO_DIR/$1"; fi
}

_print_todos() {
	local entry name shown=0
	for entry in "${STEPS[@]}"; do
		name="${entry%%:*}"
		[[ -e "$TODO_DIR/$name" ]] || continue
		if ((! shown)); then
			warn "Still to do (post-install.sh again takes these steps, --redo <step> one of them):"
			shown=1
		fi
		printf '  %s\n' "$name"
		_todo_reasons "$name"
	done
}

sudo_keepalive() {
	sudo -v
	(while true; do
		sudo -n true || true # the subshell inherits set -e; yubikey_pam runs sudo -k
		sleep 60
	done 2>/dev/null) &
	KEEPALIVE_PID=$!
	trap 'kill "$KEEPALIVE_PID" 2>/dev/null || true' EXIT
}

CURRENT_STEP=""
run_step() {
	local name="$1" fn="$2"
	CURRENT_STEP="$name"
	rm -f "$TODO_DIR/$name"
	banner "$name"
	(
		trap - ERR
		[[ "${DEBUG:-0}" == "1" ]] && set -x
		PS4='+ ${BASH_SOURCE[0]##*/}:${LINENO}:${FUNCNAME[0]:-main}: '
		"$fn"
	) 2>&1 | tee -a "$LOG_FILE"
	return "${PIPESTATUS[0]}"
}

on_error() {
	local ec=$?
	err "FAILED in step: ${CURRENT_STEP:-unknown} (exit $ec)"
	err "Step NOT marked done - fix the cause and re-run to resume here."
	err "Log: $LOG_FILE"
	exit "$ec"
}
trap on_error ERR

# --- steps -----------------------------------------------------------------

step_bootloader() {
	sudo bootctl status || true

	local esp_uuid
	esp_uuid="$(findmnt -no PARTUUID /boot/efi || true)"
	[[ -n "$esp_uuid" ]] || {
		todo "No ESP mounted at /boot/efi - the entry and Secure Boot checks need it; inspect \`efibootmgr\` and \`sudo sbctl verify\` by hand."
		return 0
	}
	info "Current ESP partuuid: $esp_uuid"
	_sync_boot_entries "$esp_uuid"
	_check_secure_boot
}

# Stale NVRAM entries = ours whose partuuid ≠ the mounted ESP (a reinstall
# makes new partitions; the old entries stay in the firmware). The current
# ones must be exactly the two UKI entries install.sh makes, Arch Linux first
# in BootOrder; anything else (one missing after a refused NVRAM write, the
# LTS one newer after a half-done recreate, an old Linux Boot Manager) is
# replaced in the same order, so Arch Linux boots by default.
_sync_boot_entries() {
	local esp_uuid="$1" line id part main_id="" lts_id="" current=()
	while IFS= read -r line; do
		id="$(grep -oE 'Boot[0-9A-Fa-f]{4}' <<<"$line" | sed 's/Boot//' || true)"
		part="$(grep -oiE '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}' <<<"$line" | head -1 || true)"
		[[ -n "$id" && -n "$part" ]] || continue
		if [[ "${part,,}" != "${esp_uuid,,}" ]]; then
			warn "Stale entry $id (partuuid $part):"
			printf '  %s\n' "$line"
			confirm "Delete boot entry $id?" && sudo efibootmgr -b "$id" -B
			continue
		fi
		current+=("$id")
		case $line in
			*"* Arch Linux LTS"$'\t'*'\EFI\BOOT\BOOTX64.EFI'*) lts_id="$id" ;;
			*"* Arch Linux"$'\t'*'\EFI\Linux\arch-linux.efi'*) main_id="$id" ;;
		esac
	done < <(sudo efibootmgr -v | grep -iE 'Arch Linux|Linux Boot Manager' || true)

	local order
	order="$(efibootmgr | sed -n 's/^BootOrder: //p')"
	[[ ${#current[@]} -eq 2 && -n "$main_id" && -n "$lts_id" && "$order," == "$main_id,"* ]] && return 0
	warn "NVRAM does not hold the two UKI entries for this ESP with Arch Linux first - recreating them."
	# New ones first: a refused write (NVRAM full) then leaves the old entries.
	_create_boot_entries || {
		err "The firmware refused the new entry (NVRAM full?); the old entries stay and boot as before. efibootmgr -v lists what else is in there, sudo efibootmgr -b XXXX -B frees one, then post-install.sh --redo bootloader."
		return 1
	}
	for id in "${current[@]}"; do sudo efibootmgr -q -b "$id" -B; done
	efibootmgr | grep -E '^Boot(Order|[0-9A-F]{4}\* Arch Linux)'
}

_efi_byte() { od -An -tu1 -j4 -N1 "/sys/firmware/efi/efivars/$1-8be4df61-93ca-11d2-aa0d-00e098032b8c" 2>/dev/null | tr -d ' '; }

# install.sh enrolls the keys only when the firmware is in Setup Mode and
# sbctl agrees; Setup Mode at first boot gets the offer again here. Any other
# state short of enforcing means signed UKIs that nothing verifies yet,
# unless install.sh warned that keys or signing failed: enroll-keys then
# fails (no keys) or locks the UKIs out (keys, unsigned UKI). Exit code for
# a key hierarchy that fails to load; sbctl verify exits 0 for an unsigned,
# absent, truncated or unreadable UKI, so each one has to read "<path> is
# signed", as in install.sh. Short of enforcing, the step stays open.
_check_secure_boot() {
	local uki verify rc=0 unsigned=0
	local ukis=(/boot/efi/EFI/Linux/arch-linux.efi /boot/efi/EFI/BOOT/BOOTX64.EFI)
	verify="$(sudo sbctl verify "${ukis[@]}" 2>&1)" || rc=$?
	for uki in "${ukis[@]}"; do
		[[ "$verify" == *"$uki is signed"* ]] || unsigned=1
	done
	if ((rc != 0 || unsigned)); then
		printf '%s\n' "$verify"
		todo "Keys or signatures missing (sbctl verify above): Fresh keys (README, Recovery) before anything enrolls; with the keys already in the firmware, sudo mkinitcpio -P re-signs."
	elif [[ "$(_efi_byte SetupMode)" == 1 ]]; then
		_offer_enroll
	elif [[ "$(_efi_byte SecureBoot)" != 1 ]]; then
		todo "Secure Boot not enforcing: keys enrolled during this boot take effect after a reboot; otherwise F1 → Security → Secure Boot → On. A Secure Boot Violation after that means the keys are not in: Reset to Setup Mode, boot, sudo sbctl enroll-keys -i (README, Recovery)."
	else
		success "Secure Boot enforcing."
	fi
}

# Never --microsoft (the point) and never --yes-this-might-brick-my-machine.
# An option ROM in the TPM event log is firmware on some device that the new
# db would not let run: which device it is decides between -i --tpm-eventlog
# (its hash into db) and no enrollment, so the step names the way to find it.
_offer_enroll() {
	local out rc=0
	if ! confirm "Firmware in Setup Mode, keys not enrolled. Enroll them now (sudo sbctl enroll-keys -i)?"; then
		todo "Keys not enrolled (Setup Mode): sudo sbctl enroll-keys -i, then reboot; or post-install.sh --redo bootloader."
		return 0
	fi
	out="$(sudo sbctl enroll-keys -i 2>&1)" || rc=$?
	printf '%s\n' "$out"
	if ((rc == 0)); then
		success "Keys enrolled."
		todo "Reboot with Secure Boot On (README, Step 0), then post-install.sh again: it checks that Secure Boot enforces and closes this step."
		return 0
	fi
	case "$out" in
	*"Found OptionROM"*) todo "sbctl found an option ROM in the TPM event log (above; of the flags it lists only --tpm-eventlog fits here). Find the device first: sudo pacman -S tpm2-tools; sudo tpm2_eventlog /sys/kernel/security/tpm0/binary_bios_measurements | grep -A25 EV_EFI_BOOT_SERVICES_DRIVER. Hardware that belongs: sudo sbctl enroll-keys -i --tpm-eventlog (README, Recovery)." ;;
	*"Could not find any TPM Eventlog"*) todo "No TPM event log, sbctl refuses: F1 → Security → Security Chip → On (README, Step 0), boot, post-install.sh --redo bootloader." ;;
	*) todo "sbctl enroll-keys -i failed (above): fix the cause, then post-install.sh --redo bootloader." ;;
	esac
}

# The firmware boots the UKIs directly; same two entries, same order as
# install.sh (the last one created boots by default). Chained: the caller
# runs this on the left of ||, where set -e is off.
_create_boot_entries() {
	local esp disk partno
	esp="$(findmnt -no SOURCE /boot/efi)"
	disk="/dev/$(lsblk -no PKNAME "$esp")"
	partno="$(cat "/sys/class/block/${esp##*/}/partition")"
	sudo efibootmgr -q -c -d "$disk" -p "$partno" -L "Arch Linux LTS" -l '\EFI\BOOT\BOOTX64.EFI' &&
		sudo efibootmgr -q -c -d "$disk" -p "$partno" -L "Arch Linux" -l '\EFI\Linux\arch-linux.efi'
}

step_network() {
	if curl -fsSI --max-time 5 https://archlinux.org >/dev/null 2>&1; then
		success "Online."
		return 0
	fi
	warn "Offline - connecting Wi-Fi."
	nmcli device wifi list
	local ssid
	printf 'SSID: ' >/dev/tty
	read -r ssid </dev/tty
	nmcli device wifi connect "$ssid" --ask
}

# NetworkManager re-checks connectivity every 300 s by default; after a router
# outage the shell shows "limited" for minutes although the link is back. 60 s
# keeps the status honest without spamming the check URL.
step_nm_connectivity() {
	sudo mkdir -p /etc/NetworkManager/conf.d
	sudo tee /etc/NetworkManager/conf.d/connectivity.conf >/dev/null <<'EOF'
[connectivity]
interval=60
EOF
	sudo nmcli general reload conf 2>/dev/null || true
}

step_snapper() {
	if sudo snapper list-configs | grep -qE '^root\s'; then
		success "snapper root config exists."
	else
		# A failed umount must stop here: rm -rf on a mounted @snapshots would
		# walk into the snapshot tree.
		! mountpoint -q /.snapshots || sudo umount /.snapshots
		sudo rm -rf /.snapshots
		sudo snapper -c root create-config /
		sudo btrfs subvolume delete /.snapshots || true
		sudo mkdir /.snapshots
		sudo mount -a
		sudo chmod 750 /.snapshots
	fi
	# snap-pac pre/post pairs use the number cleanup (snap-restore picks the
	# newest pre); the template keeps 50 of those and 10 monthly plus 10 yearly
	# timeline snapshots of root
	sudo snapper -c root set-config \
		TIMELINE_LIMIT_HOURLY=5 TIMELINE_LIMIT_DAILY=7 \
		TIMELINE_LIMIT_MONTHLY=0 TIMELINE_LIMIT_YEARLY=0 \
		NUMBER_LIMIT=20

	if sudo snapper list-configs | grep -qE '^home\s'; then
		success "snapper home config exists."
	else
		sudo snapper -c home create-config /home
	fi
	sudo snapper -c home set-config \
		TIMELINE_LIMIT_HOURLY=5 TIMELINE_LIMIT_DAILY=7 \
		TIMELINE_LIMIT_WEEKLY=4 TIMELINE_LIMIT_MONTHLY=0 TIMELINE_LIMIT_YEARLY=0
}

step_luks_header() {
	# The device under the installer's mapping, not the first LUKS device lsblk
	# lists (a second disk or an encrypted stick would sort first). -l: the
	# tree form prefixes the parent with box-drawing glyphs.
	local luks
	luks="$(lsblk -slpno NAME /dev/mapper/cryptroot 2>/dev/null | sed -n 2p || true)"
	[[ -b "$luks" ]] || {
		err "No LUKS device under /dev/mapper/cryptroot."
		return 1
	}
	info "LUKS partition: $luks"

	local dest rc=0
	dest="$(mount_usb "the LUKS header backup (any FAT/exFAT stick, the image goes to its root)")" || rc=$?
	case "$rc" in
	0) ;;
	1)
		todo "LUKS header not backed up (USB skipped)."
		return 0
		;;
	*)
		err "USB mount failed - fix the stick, then: post-install.sh --redo luks_header"
		return 1
		;;
	esac

	# Never to ~ - @home snapshots would keep a copy. Minutes in the name: a
	# second backup the same day (--redo after a keyslot change) must not fail
	# on the existing file, luksHeaderBackup refuses to overwrite.
	sudo cryptsetup luksHeaderBackup "$luks" \
		--header-backup-file "$dest/luks-header-$(date +%Y%m%d-%H%M).img"
	success "Header written. Re-take after any keyslot change."
	umount_usb
}

# Flag /run/reboot-required (tmpfs → cleared by the reboot itself) after
# packages that need one. The shell watches the file (kernel-modules-hook keeps
# the running kernel's modules in place, so their absence is no signal).
# /run/qs-apps-changed is touched whenever a .desktop file is installed or
# removed so the launcher re-reads the app list (bin/qs-apps). Orphans are
# listed after every transaction: nothing else ever mentions them. Pending
# .pacnew files go to /var/lib/pacnew-pending (not /run: they outlive a
# reboot) after any transaction touching /etc; the launcher's Packages rows
# show them and qs-pkg pacdiff rewrites the file after a merge session.
# (pacdiff -p knows the backup files of installed packages only, so a .pacsave
# left by a removed package never shows; qs-pkg remove uses -Rns, no .pacsave.)
step_pacman_hooks() {
	sudo mkdir -p /etc/pacman.d/hooks
	sudo tee /etc/pacman.d/hooks/zz-reboot-required.hook >/dev/null <<'EOF'
[Trigger]
Operation = Upgrade
Operation = Install
Type = Package
Target = linux
Target = linux-lts
Target = systemd
Target = glibc
Target = dbus
Target = dbus-broker
Target = linux-firmware
Target = amd-ucode
Target = intel-ucode
Target = mesa
Target = cryptsetup
Target = btrfs-progs

[Action]
Description = Flagging reboot-required...
When = PostTransaction
NeedsTargets
Exec = /bin/sh -c 'cat >> /run/reboot-required'
EOF
	sudo tee /etc/pacman.d/hooks/zz-qs-apps.hook >/dev/null <<'EOF'
[Trigger]
Operation = Install
Operation = Upgrade
Operation = Remove
Type = Path
Target = usr/share/applications/*.desktop

[Action]
Description = Flagging launcher app list refresh...
When = PostTransaction
Exec = /bin/sh -c 'date +%s > /run/qs-apps-changed'
EOF
	sudo tee /etc/pacman.d/hooks/zz-orphans.hook >/dev/null <<'EOF'
[Trigger]
Operation = Install
Operation = Upgrade
Operation = Remove
Type = Package
Target = *

[Action]
Description = Checking for orphaned packages...
When = PostTransaction
Exec = /bin/sh -c 'o=$(pacman -Qdtq) || exit 0; echo "orphans (pacman -Rns): $(echo $o)"'
EOF
	sudo tee /etc/pacman.d/hooks/zz-pacnew.hook >/dev/null <<'EOF'
[Trigger]
Operation = Install
Operation = Upgrade
Operation = Remove
Type = Path
Target = etc/*

[Action]
Description = Listing pacnew files...
Depends = pacman-contrib
When = PostTransaction
Exec = /bin/sh -c 'f=/var/lib/pacnew-pending; pacdiff -o | tee "$f"; [ -s "$f" ] || rm -f "$f"'
EOF
}

# Intel GPU busy % needs the i915 PMU → CAP_PERFMON. Build the tiny helper
# from bin/src, install root-owned (a user-writable file would lose the cap).
step_gpu_helper() {
	[[ -d /sys/bus/event_source/devices/i915 ]] || {
		info "No i915 PMU (not an Intel GPU) - Metrics falls back to sysfs."
		return 0
	}
	local src="$DOTFILES/bin/src/qs-gpu-busy.c" tmp
	tmp="$(mktemp)"
	gcc -O2 -Wall -o "$tmp" "$src"
	sudo install -o root -g root -m 755 "$tmp" /usr/local/bin/qs-gpu-busy
	sudo setcap cap_perfmon=ep /usr/local/bin/qs-gpu-busy
	rm -f "$tmp"
}

# Charge limit 75→80 % through UPower (persists in its own state; no TLP).
# Lithium cells age fastest sitting full; the Battery popup can flip it (`c`).
step_battery_limit() {
	local out
	out="$("$DOTFILES/bin/qs-battery" status)"
	[[ "$out" == *'"supported":true'* ]] || {
		info "Battery charge thresholds not supported - skipping."
		return 0
	}
	"$DOTFILES/bin/qs-battery" limit on
}

# pam_u2f ahead of the password for login, sudo and polkit. Not in system-auth:
# that stack also serves sshd (and su has its own), where "sufficient" would
# log in anyone holding a plugged key. The lock screen has its own services
# (lock_pam). The cue names the way out: while the token waits for a touch the
# tty still echoes, so a password typed then shows in clear and is discarded.
step_yubikey_pam() {
	local tmp
	tmp="$(mktemp)"
	pause "Insert YubiKey #1, then Enter (asks FIDO2 PIN once + touch)"
	pamu2fcfg -o pam://arch-yubikey -i pam://arch-yubikey >"$tmp"
	pause "Now swap to YubiKey #2, then Enter"
	pamu2fcfg -n -o pam://arch-yubikey -i pam://arch-yubikey >>"$tmp"

	# group-readable: the Quickshell lock screen runs pam_u2f as the user
	sudo install -o root -g "$(id -gn)" -m 640 "$tmp" /etc/u2f_mappings
	rm -f "$tmp"

	local rule='auth sufficient pam_u2f.so authfile=/etc/u2f_mappings cue [cue_prompt=Touch the YubiKey, or unplug it and type the password] origin=pam://arch-yubikey appid=pam://arch-yubikey'
	# sudo and login: the packages' own files, rule above their `auth include`
	# line (login: after pam_nologin; pacnew on upgrade, pacdiff keeps it)
	local f
	for f in sudo login; do
		sudo sed -i -e '/pam_u2f\.so/d' \
			-e "0,/^auth[[:space:]]\+include/s|^auth[[:space:]]\+include|${rule}\n&|" "/etc/pam.d/$f"
		grep -q '^auth sufficient pam_u2f\.so' "/etc/pam.d/$f" || {
			err "/etc/pam.d/$f: no auth include line to put pam_u2f above; file layout changed."
			return 1
		}
	done
	# polkit-1: vendor file in /usr/lib/pam.d, an /etc copy takes precedence
	[[ -r /usr/lib/pam.d/polkit-1 ]] || {
		err "missing /usr/lib/pam.d/polkit-1 (polkit moved its PAM file; adjust this step)"
		return 1
	}
	{
		printf '#%%PAM-1.0\n# Written by post-install.sh (yubikey_pam): /usr/lib/pam.d/polkit-1 plus pam_u2f.\n%s\n' "$rule"
		grep -vE '^\s*(#|$)' /usr/lib/pam.d/polkit-1
	} | sudo install -o root -g root -m 644 /dev/stdin /etc/pam.d/polkit-1

	info "Testing (touch a key):"
	sudo -k
	sudo true && success "sudo works." || warn "Test failed - password still works; verify /etc/pam.d/sudo before logging out."
}

# PAM services for the Quickshell lock screen (quickshell/lock/Locker.qml).
# Password: system-auth's unix stack without pam_systemd_home (no homed here)
# and without nullok. YubiKey: pam_u2f alone, presence only (no PIN), on a
# second PAM context that waits for a touch while the password field is live.
# pam_faillock keeps its tally in /run/faillock/$USER inside a root-only dir;
# the lock screen runs PAM as the user and cannot create that file, so a
# tmpfiles rule creates it at boot (same owner and mode pam_faillock uses).
step_lock_pam() {
	sudo install -o root -g root -m 644 /dev/stdin /etc/pam.d/qs-lock-password <<-'EOF'
		#%PAM-1.0
		# Quickshell lock screen, password. Written by post-install.sh (lock_pam).
		auth       required                    pam_faillock.so  preauth
		auth       [success=1 default=bad]     pam_unix.so      try_first_pass
		auth       [default=die]               pam_faillock.so  authfail
		auth       optional                    pam_permit.so
		auth       required                    pam_env.so
		auth       required                    pam_faillock.so  authsucc
		# inert: quickshell's PamContext only calls pam_authenticate
		account    include                     system-auth
	EOF
	sudo install -o root -g root -m 644 /dev/stdin /etc/pam.d/qs-lock-u2f <<-'EOF'
		#%PAM-1.0
		# Quickshell lock screen, YubiKey touch. Written by post-install.sh (lock_pam).
		auth       required   pam_u2f.so  authfile=/etc/u2f_mappings cue origin=pam://arch-yubikey appid=pam://arch-yubikey
		# inert: quickshell's PamContext only calls pam_authenticate
		account    include    system-auth
	EOF
	sudo install -o root -g root -m 644 /dev/stdin /etc/tmpfiles.d/qs-faillock.conf <<-EOF
		# Written by post-install.sh (lock_pam): faillock tally the user-run lock screen can update.
		f /run/faillock/$(id -un) 0660 $(id -un) root -
	EOF
	sudo systemd-tmpfiles --create /etc/tmpfiles.d/qs-faillock.conf
	success "PAM services qs-lock-password and qs-lock-u2f written, faillock tally file created."
}

# Lid and power key. logind owns the lid: shut and undocked it suspends, then
# hibernates (HibernateDelaySec=1h, install.sh), on battery and on AC alike;
# swayidle's before-sleep locks on the way down. Docked (an external display
# connected and enabled, or a dock reporting its switch) it does nothing but
# sway folds the panel away (sway/config bindswitch) and the idle ladder alone
# applies; logind re-checks that after every event while the lid stays shut,
# so undocking a shut laptop sleeps it. The power key does what the lid does
# (logind's default is poweroff, sway binds nothing, so one accidental press
# ended the session); a 5 s hold powers off cleanly, the way out of a hung
# session (logind's default: ignore).
step_lid() {
	sudo install -D -o root -g root -m 644 /dev/stdin /etc/systemd/logind.conf.d/00-lid.conf <<-'EOF'
		# Written by post-install.sh (lid).
		[Login]
		# undocked: sleep at once; docked (external display up): nothing,
		# logind's default for HandleLidSwitchDocked
		HandleLidSwitch=suspend-then-hibernate
		HandlePowerKey=suspend-then-hibernate
		HandlePowerKeyLongPress=poweroff
	EOF
	sudo systemctl reload systemd-logind
	success "Lid and power key policy written (00-lid.conf), logind reloaded."
}

# yay for AUR-only desktop apps (slack-desktop, zoom). yay-bin: no Go toolchain.
# Built via bin/yay-git so the GitHub mirror covers AUR outages. makepkg's
# default OPTIONS has debug on, which splits a -debug package out of every
# build and makepkg -si installs it; off system-wide before the first build.
# The same drop-in lets a build use every core (stock MAKEFLAGS is unset, one
# job) and keeps src, pkg and the finished package on the /tmp tmpfs: nothing
# touches the disk, the package is installed from there and gone by the next
# boot (tmpfiles: 10 days). A build bigger than the tmpfs (half of RAM) fails
# there; a batch of the four -bin packages peaks around 4 GB. The package has
# to leave ~/.cache/yay because yay's cleanAfter (yay/config.json) deletes
# downloaded sources only and keeps every *.pkg.* file; makepkg creates the
# directory. No compression: the file is read once by pacman -U.
step_aur_helper() {
	sudo install -D -o root -g root -m 644 /dev/stdin /etc/makepkg.conf.d/local.conf <<-'EOF'
		# Written by post-install.sh (aur_helper). Local builds: no -debug split
		# packages, all cores, src/pkg and the package on tmpfs, uncompressed.
		OPTIONS+=(!debug)
		MAKEFLAGS="-j$(nproc)"
		BUILDDIR=/tmp/makepkg
		PKGDEST=/tmp/makepkg
		PKGEXT='.pkg.tar'
	EOF
	# Before yay's first run (webapps): yay makes ~/.config/yay a real
	# directory when it finds none, which the dotfiles step then refuses to
	# replace. That step links it again, the same link.
	link "$DOTFILES/yay" "$XDG_CONFIG_HOME/yay"
	if pacman -Q yay >/dev/null 2>&1; then
		echo "yay already installed"
		return 0
	fi
	"$DOTFILES/bin/yay-git" yay-bin
}

# LibreWolf ≥ 156 keeps its profile in $XDG_CONFIG_HOME/librewolf/librewolf and
# reads the overrides from $XDG_CONFIG_HOME/librewolf/librewolf/
# librewolf.overrides.cfg (yes, twice); the legacy ~/.librewolf path gets a
# symlink. The overrides live in the repo (librewolf/librewolf.overrides.cfg,
# linked; earlier runs wrote the file itself, that copy goes). Looks come from
# librewolf/chrome (userChrome.css, userContent.css): autoconfig cannot load
# them for every profile (general.config.sandbox_enabled is a default pref in
# omni.ja, left on), so the dir is linked into each profile that has a
# prefs.js; a profile made later needs `post-install.sh --redo librewolf`.
# Extensions that every profile gets (1Password, AdNauseam, Dark Reader,
# Vimium C, Sidebery) and Sidebery's settings come from the system policy file
# /etc/librewolf/policies/policies.json, which the browser reads INSTEAD of
# the package's /usr/lib/librewolf/distribution/policies.json: so
# /usr/local/bin/librewolf-policies (bin/src) merges librewolf/policies.d.json
# over the package file, root-owned copies under /etc/librewolf (root must not
# read a user-writable file), and a pacman hook reruns it when the package
# changes. Never create /etc/librewolf/librewolf.cfg: it would replace
# LibreWolf's whole hardening cfg the same way; a system-wide pref would go to
# /etc/librewolf/defaults/pref/*.js. The browser runs unconfined, Firefox's
# own content sandbox and nothing around it: 1Password's app integration (step
# 1password) has the browser spawn a setgid helper, which no firejail profile
# allows without giving up seccomp and nonewprivs, i.e. the jail. The
# librewolf.local of earlier runs goes; the firecfg step jails Slack only.
# Without an explicit default browser GIO takes the first mimeinfo.cache
# entry, alphabetical: brave-origin.desktop once the webapps step has
# installed it (that is how the default flipped the day the firecfg copy of
# librewolf.desktop went). Set when the user has none, left alone afterwards
# (qs-defaults changes it). A manual proxy with credentials (Settings >
# Network) asks for them on every start and never offers to save them: the
# first 407 of a start comes from a request without a tab (extension or
# browser background traffic), a prompt without a tab has no place for the
# save doorhanger, and the answer is cached for the session, so no tab ever
# prompts; signon.autologin.proxy would only fill in a login imported by hand
# (about:logins, url moz-proxy://HOST:PORT with the proxy's realm). The
# FoxyProxy extension keeps the credentials in its own settings and answers
# the 407 itself, so the proxy is set up there, nothing here.
step_librewolf() {
	local cfg="${XDG_CONFIG_HOME:-$HOME/.config}/librewolf/librewolf"
	sudo rm -f /etc/firejail/librewolf.local
	mkdir -p "$cfg" "$HOME/.librewolf"
	if [[ -f "$cfg/librewolf.overrides.cfg" && ! -L "$cfg/librewolf.overrides.cfg" ]]; then
		rm -f "$cfg/librewolf.overrides.cfg" # earlier runs wrote the file itself
	fi
	link "$DOTFILES/librewolf/librewolf.overrides.cfg" "$cfg/librewolf.overrides.cfg"
	ln -sfn "$cfg/librewolf.overrides.cfg" "$HOME/.librewolf/librewolf.overrides.cfg"
	local profile n=0
	for profile in "$cfg"/*/; do
		[[ -f "$profile/prefs.js" ]] || continue
		if link "$DOTFILES/librewolf/chrome" "${profile%/}/chrome"; then
			n=$((n + 1))
		else
			todo "chrome/ not linked into $profile (a real chrome/ dir is there: move it away, then --redo librewolf)."
		fi
	done
	success "librewolf.overrides.cfg linked (legacy ~/.librewolf symlinked); chrome/ linked into $n profile(s)."
	sudo pacman -S --needed --noconfirm jq
	sudo install -D -o root -g root -m 644 "$DOTFILES/librewolf/policies.d.json" /etc/librewolf/policies.d.json
	sudo install -o root -g root -m 644 "$DOTFILES/librewolf/sidebery.css" /etc/librewolf/sidebery.css
	sudo install -o root -g root -m 755 "$DOTFILES/bin/src/librewolf-policies" /usr/local/bin/librewolf-policies
	sudo tee /etc/pacman.d/hooks/zz-librewolf-policies.hook >/dev/null <<-'EOF'
		[Trigger]
		Operation = Install
		Operation = Upgrade
		Type = Package
		Target = librewolf
		Target = librewolf-bin

		[Action]
		Description = Merging the LibreWolf system policies (post-install.sh librewolf)...
		Depends = jq
		When = PostTransaction
		Exec = /usr/local/bin/librewolf-policies
	EOF
	sudo /usr/local/bin/librewolf-policies
	info "Restart LibreWolf. about:policies lists the result (Errors tab empty); Ctrl+E opens Sidebery, the native tab strip hides while it is open."
	info "Per profile, about:config, reset to default: sidebar.visibility, sidebar.main.tools and sidebar.verticalTabs (the launcher userChrome.css hides must not expand on hover; Firefox's vertical tabs would sit next to Sidebery's)."
	local mimeapps="${XDG_CONFIG_HOME:-$HOME/.config}/mimeapps.list"
	if ! awk '/^\[/ {s = $0} s == "[Default Applications]" && /^x-scheme-handler\/http=/ {f = 1} END {exit !f}' "$mimeapps" 2>/dev/null; then
		xdg-mime default librewolf.desktop x-scheme-handler/http x-scheme-handler/https text/html
		info "librewolf.desktop is the default browser (none was set in $mimeapps)."
	fi
}

# Page-1 HMAC of a Zoom SQLCipher database under the key in $2: page size
# 1024, PBKDF2-SHA512 with 4000 rounds, HMAC-SHA512 over ciphertext, IV and
# page number, the parameters Zoom's build uses (they were established against
# zoomus.zmdb.kvs.enc.db, which random_key opens). Exit 0 when the key fits.
_zoom_db_opens() {
	ZOOM_KEY="$2" python3 - "$1" <<-'EOF'
		import os
		import sys
		import hmac
		import hashlib
		import pathlib


		with pathlib.Path(sys.argv[1]).open("rb") as f:
		    data = f.read(1024)
		salt = data[:16]
		key = hashlib.pbkdf2_hmac("sha512", os.environ["ZOOM_KEY"].encode(), salt, 4000, 32)
		hkey = hashlib.pbkdf2_hmac("sha512", key, bytes(b ^ 0x3A for b in salt), 2, 32)
		mac = hmac.new(hkey, data[16:960] + (1).to_bytes(4, "little"), "sha512").digest()
		sys.exit(0 if hmac.compare_digest(mac, data[960:1024]) else 1)
	EOF
}

# Zoom opens its main database ~/.zoom/data/zoomus.enc.v2.db (account,
# session, meeting history; SQLCipher) with random_key from zoom.conf. When
# that fails it sets the file aside as .decfail and creates a new one, keyed
# with the device id (deviceID in zoomus.conf) instead of random_key, so the
# next open fails the same way: every start begins signed out, jailed or not.
# The jail of the first days started it: the stock profile bind-mounts the two
# conf files one by one, Qt's save-by-rename cannot replace a mount point, so
# zoom.conf stayed 0 bytes and every cold start made a new random_key, the
# first failed open came from that. Set aside while Zoom is stopped (the main
# database, zoommeeting.enc.v2.db when it fails the same check, their journals
# and .decfail files, to ~/.zoom/data.decfail-<timestamp>), the fresh-create
# path at the next start keys the files with random_key and one sign-in lasts
# (as long as random_key itself persists: the conf symlinks into
# ~/.config/zoom, no jail). Per-user databases of accounts first seen under a
# lost key are re-created once at that account's next sign-in (a burst of
# `hmac check failed` in ~/.zoom/logs/zoom_stdout_stderr.log, fail_count in
# zoom.conf counts up), chat and contacts come back from the server;
# usage_stats_db/usage_stats.db from the first jailed start, which neither key
# opens, stays: Zoom opens it every 15 minutes (two more `hmac check failed`
# lines each time) and has never replaced it. Gate: zoomus.zmdb.kvs.enc.db
# opens with random_key (the parameters fit this build), the main database
# does not, and its .decfail lies next to it (Zoom itself has declared the
# failure).
_zoom_db_repair() {
	# random_key stays out of the DEBUG=1 trace: the log is world-readable,
	# zoom.conf is not. The options come back at return.
	local -
	{ set +x; } 2>/dev/null
	local data="$HOME/.zoom/data" conf="$XDG_CONFIG_HOME/zoom/zoom.conf" key bak db
	[[ -f "$data/zoomus.enc.v2.db.decfail" && -f "$data/zoomus.enc.v2.db" && -f "$data/zoomus.zmdb.kvs.enc.db" && -f "$conf" ]] || return 0
	command -v python3 >/dev/null || return 0
	key=$(sed -nE 's/^random_key="?([^"]*)"?$/\1/p' "$conf")
	if [[ -z $key ]]; then
		grep -q '^random_key=' "$conf" && warn "random_key in $conf has a shape this step does not read; Zoom's databases left alone."
		return 0
	fi
	if ! _zoom_db_opens "$data/zoomus.zmdb.kvs.enc.db" "$key"; then
		warn "Zoom's databases do not open with random_key under the known parameters; left alone."
		return 0
	fi
	_zoom_db_opens "$data/zoomus.enc.v2.db" "$key" && return 0
	if pgrep -x 'zoom|ZoomLauncher' >/dev/null; then
		warn "Zoom's main database does not open with random_key, and Zoom is running: quit it and --redo firecfg."
		return 0
	fi
	bak="$data.decfail-$(date +%Y%m%d-%H%M%S)"
	mkdir -p "$bak"
	for db in zoomus.enc.v2.db zoommeeting.enc.v2.db; do
		[[ -f "$data/$db.decfail" ]] && mv "$data/$db.decfail" "$bak/"
		if [[ -f "$data/$db" ]] && ! _zoom_db_opens "$data/$db" "$key"; then
			mv "$data/$db" "$bak/"
			[[ -f "$data/$db-journal" ]] && mv "$data/$db-journal" "$bak/"
		fi
	done
	warn "Zoom's main database does not open with random_key while zoomus.zmdb.kvs.enc.db does (the loop of the jailed days, every start began signed out); set aside in $bak. Sign in once at the next start."
}

# Firejail, opt-in: Slack, the closed-source client that would otherwise read
# the whole home, and nothing else. firecfg's own way (a symlink for every
# installed program among the ~1000 names in firecfg.config, so each new
# install arrived jailed) cost a profile gap per program: Slack's sign-in,
# Zoom's sign-in and login persistence, 1Password's helper under the browser.
# Zoom left the list after its gaps were closed one by one (sign-in hand-off,
# singleton socket, settings files, all once in zoom.local), and the damage of
# the settings-file gap outlived the jail: the lost random_key left the main
# database keyed wrong and Zoom's own recovery kept it that way,
# _zoom_db_repair above has the story and the fix. The zoom.local of earlier runs goes; the
# ~/.config/zoomus.conf and zoom.conf symlinks into ~/.config/zoom an earlier
# run made stay, Qt resolves them and Zoom writes through them unjailed as
# well. The list below is the whole policy, bin/src/firejail-optin applies it:
# a symlink per name in /usr/local/bin, ahead of /usr/bin, as firecfg makes
# them, so /etc/firejail/<name>.profile and <name>.local apply and
# `firejail --list` shows the jails; the symlinks of earlier runs go (a name
# added here, --redo firecfg; a program without a profile gets default.profile,
# loose and of little use). A .desktop file whose Exec spells /usr/bin/<name>
# out bypasses the symlink, so the helper writes a copy with the bare name to
# ~/.local/share/applications for each jailed program, and removes the copies
# it and firecfg made for programs not on the list: a copy shadows the
# package's file for good, and `firecfg --fix` picks programs by profile, not
# by symlink, so it kept making one for LibreWolf. Then mimeinfo.cache of that
# directory: GIO takes a user-dir entry's types from that cache alone, so until
# then the copied slack.desktop was no slack:// handler. The hook runs the
# helper after every transaction that touches /usr/bin (slack comes from the
# AUR after this step; an upgrade's new .desktop file is copied again, a
# removal drops symlink and copy); the copies are the desktop user's,
# $SUDO_USER (setpriv, not runuser: no PAM session, so no lastlog2 "Last login"
# rewrite per transaction).
step_firecfg() {
	local -a jailed=(slack)
	local p names="${jailed[*]}"
	sudo rm -f /etc/firejail/zoom.local
	sudo install -o root -g root -m 755 "$DOTFILES/bin/src/firejail-optin" /usr/local/bin/firejail-optin
	sudo tee /etc/pacman.d/hooks/firecfg.hook >/dev/null <<EOF
[Trigger]
Operation = Install
Operation = Upgrade
Operation = Remove
Type = Path
Target = usr/bin/*

[Action]
Description = Refreshing firejail symlinks (post-install.sh firecfg: $names)...
Depends = firejail
When = PostTransaction
Exec = /usr/local/bin/firejail-optin $names
EOF
	# Slack's "Sign in to Slack" hands the login URL to xdg-open (Electron's
	# shell.openExternal), which the stock private-bin leaves out; a browser
	# started inside the jail would be a stranger anyway (tmpfs home, no
	# profile). flatpak-xdg-utils' xdg-open is one OpenURI portal call, the host
	# opens the URL in the running LibreWolf. The way back, slack:// from the
	# browser, is the fixed slack.desktop: a second `slack` in a new jail, which
	# hands the URL to the running one over its single-instance socket (the
	# stock profile shares /tmp).
	sudo pacman -S --needed --noconfirm flatpak-xdg-utils
	sudo install -D -o root -g root -m 644 /dev/stdin /etc/firejail/slack.local <<-'EOF'
		# Written by post-install.sh (firecfg): URLs go to the host's browser
		# through the OpenURI portal. Electron runs xdg-open, absent from the
		# stock private-bin; this one is a D-Bus call to the portal. The portal
		# checks the bus peer's /proc/<pid>/root, so `noroot` here breaks it
		# unless `dbus-user filter` with a talk rule for
		# org.freedesktop.portal.Desktop comes along (xdg-dbus-proxy becomes
		# the peer).
		env PATH=/usr/lib/flatpak-xdg-utils:/usr/local/bin:/usr/bin
	EOF
	sudo /usr/local/bin/firejail-optin "${jailed[@]}"
	for p in "${jailed[@]}"; do
		if [[ -L "/usr/local/bin/$p" ]]; then
			info "/usr/local/bin/$p -> firejail"
		else
			info "$p is not installed; the hook adds the symlink once it is."
		fi
	done
	firejail --list 2>/dev/null | grep -q 'firejail /usr/bin/zoom' && warn "Zoom is running jailed: quit it, the next start runs unconfined."
	_zoom_db_repair
	return 0
}

# Web apps (launcher Packages > Add web app, bin/qs-webapp) open in Brave
# Origin: a chromeless --app window per site, a browser profile per host under
# ~/.local/share/qs-webapp. LibreWolf has no app mode (Firefox dropped it in
# 86, --kiosk is fullscreen). brave-origin-bin is AUR; yay-git when the AUR is
# down, like the pacman step's picker. Unconfined like LibreWolf, Chromium's
# own sandbox (firecfg step: Slack only); the firejail files of earlier runs
# go. The icon directory exists before the shell starts: Qt lists an icon
# theme's base directories once, one created later is not searched until a
# restart.
step_webapps() {
	sudo rm -f /etc/firejail/brave-origin.profile /etc/firejail/brave-origin.local /etc/firejail/firecfg.d/10-webapps.conf
	mkdir -p "${XDG_DATA_HOME:-$HOME/.local/share}/icons/hicolor/256x256/apps"
	if pacman -Q brave-origin-bin >/dev/null 2>&1; then
		echo "brave-origin-bin already installed"
	elif curl -sf --connect-timeout 5 --max-time 15 'https://aur.archlinux.org/rpc/?v=5&type=info&arg=brave-origin-bin' >/dev/null; then
		yay -S --needed aur/brave-origin-bin
	else
		warn "AUR unreachable - building brave-origin-bin from the GitHub mirror."
		"$DOTFILES/bin/yay-git" brave-origin-bin
	fi
}

# 1Password's app integration: the extension unlocks with the desktop app's
# session, so a YubiKey touch through polkit (the app has system
# authentication on) instead of the account password per profile per browser
# start. Two Linux-only conditions. The helper the browser spawns
# (/opt/1Password/1Password-BrowserSupport, setgid onepassword; the reason the
# browser is not jailed) takes its parent by binary name: a built-in list
# (firefox, firefox-bin, firefox-esr, chrome, chromium, chromium-browser, brave,
# msedge, Vivaldi, Opera) plus /etc/1password/custom_allowed_browsers, owned
# and writable by root only, one name per line, no patterns. A fork needs its
# name there; the usual ones are listed ahead (the name is the basename of
# /proc/<pid>/exe of the browser's main process). The manifest side: every
# Firefox fork reads ~/.mozilla/native-messaging-hosts, which 1Password
# writes; a Chromium fork 1Password does not know needs
# ~/.config/<fork>/NativeMessagingHosts/com.1password.1password.json, a
# symlink to the chromium copy. Flatpak or Snap browsers: no native messaging
# at all. Second, a Secret Service on the session bus for the account's 2FA
# device token: without one 1Password logs SystemKeyringError and treats each
# app start as a new device. sway brings no keyring: gnome-keyring, which
# D-Bus starts on the first request (org.freedesktop.secrets), with a default
# keyring made here in its plain on-disk format, what an empty password in its
# own dialog produces: login is a YubiKey touch, so PAM has no password to
# unlock an encrypted keyring with. LUKS covers it at rest, file modes at
# runtime, the same as ~/.ssh. Chromium-family programs on sway (Brave, Slack,
# Zoom's CEF) pick their key store by desktop, not by keyring presence, and
# stay on plain text: nothing else changes.
step_1password() {
	local kr="${XDG_DATA_HOME:-$HOME/.local/share}/keyrings"
	sudo install -D -o root -g root -m 644 /dev/stdin /etc/1password/custom_allowed_browsers <<-'EOF'
		librewolf
		zen
		zen-bin
		floorp
		floorp-bin
		waterfox
		waterfox-bin
		mullvad-browser
		thorium
		thorium-browser
	EOF
	sudo pacman -S --needed --noconfirm gnome-keyring libsecret
	if [[ ! -e "$kr/default" ]]; then
		mkdir -p "$kr"
		chmod 700 "$kr"
		[[ -e "$kr/Default_keyring.keyring" ]] || printf '[keyring]\ndisplay-name=Default keyring\nctime=%s\nmtime=0\nlock-on-idle=false\nlock-after=false\n' "$(date +%s)" >"$kr/Default_keyring.keyring"
		chmod 600 "$kr/Default_keyring.keyring"
		printf 'Default_keyring' >"$kr/default"
		# reads its directory at start; D-Bus starts it again on the next request
		pkill -u "$UID" -x gnome-keyring-d || true
	fi
	# A round trip without a prompt; an encrypted or locked keyring would hang
	# on gcr's dialog instead.
	if printf 'probe' | timeout 10 /usr/bin/secret-tool store --label='post-install probe' post-install probe &&
		[[ "$(timeout 10 /usr/bin/secret-tool lookup post-install probe)" == probe ]]; then
		timeout 10 /usr/bin/secret-tool clear post-install probe || true
		success "Secret Service answers (gnome-keyring, plain default keyring)."
	else
		err "secret-tool round trip failed: no Secret Service, or the default keyring in $kr asks for a password."
		return 1
	fi
	info "Quit 1Password and every browser, start 1Password, then the browser: the extension unlocks with the app (system authentication) from here on."
}

# Replaces a symlink or nothing. A real file or directory at $dest is the
# user's (a ~/.local/bin full of shims, a config dir an app wrote first):
# the step stops and names it instead of deleting it.
link() {
	local src="$1" dest="$2"
	[[ -e "$src" ]] || {
		err "missing: $src"
		return 1
	}
	if [[ -e "$dest" && ! -L "$dest" ]]; then
		err "not a symlink, move it away first: $dest"
		return 1
	fi
	rm -f "$dest"
	mkdir -p "$(dirname "$dest")"
	ln -sf "$src" "$dest"
	info "$dest -> $src"
}

step_dotfiles() {
	local pkg
	for pkg in bat fastfetch git kitty nvim qt6ct quickshell ruff sway tmux ty wallpapers xdg-desktop-portal yay yazi zsh; do
		link "$DOTFILES/$pkg" "$XDG_CONFIG_HOME/$pkg"
	done
	link "$DOTFILES/gtk" "$XDG_CONFIG_HOME/gtk-3.0" # same gtk.css + settings.ini for GTK 3 and 4
	link "$DOTFILES/gtk" "$XDG_CONFIG_HOME/gtk-4.0"
	link "$DOTFILES/jj/config.toml" "$XDG_CONFIG_HOME/jj/config.toml"
	link "$DOTFILES/containers/containers.conf" "$XDG_CONFIG_HOME/containers/containers.conf"
	link "$DOTFILES/containers/registries.conf" "$XDG_CONFIG_HOME/containers/registries.conf"
	# One unit, not the dir: `systemctl --user enable` writes its .wants
	# symlinks next to it. The user manager reads unit files at start and on
	# daemon-reload (no manager at a chroot or tty-only run: skipped).
	link "$DOTFILES/systemd/user/sway-session.target" "$XDG_CONFIG_HOME/systemd/user/sway-session.target"
	systemctl --user daemon-reload 2>/dev/null || true
	link "$DOTFILES/zsh/.zshenv" "$HOME/.zshenv" # only file in $HOME; bootstraps ZDOTDIR
	link "$DOTFILES/bin" "$HOME/.local/bin"      # qs-* helper scripts (sway binds + Quickshell call them)
	local entry
	for entry in "$DOTFILES"/applications/*.desktop; do # nvim and yazi wrapped in kitty: usable as xdg-open defaults
		link "$entry" "$HOME/.local/share/applications/${entry##*/}"
	done
	# GIO reads a user-dir entry's types from the user dir's cache (bin/qs-defaults
	# refreshes it too); pacman's hook only covers /usr/share.
	update-desktop-database "$HOME/.local/share/applications"
	mkdir -p "$HOME/.local/state/qs/toggles"

	[[ -s "$HOME/.zshrc" ]] || rm -f "$HOME/.zshrc" # install.sh's empty placeholder; a file with content stays
	# xdg-user-dirs 0.20+ defaults PROJECTS to ~/Projects; repos live in
	# ~/projects (install.sh clones there), so register that and drop the stray.
	xdg-user-dirs-update --set PROJECTS "$HOME/projects"
	xdg-user-dirs-update
	[[ -d "$HOME/Projects" ]] && rmdir --ignore-fail-on-non-empty "$HOME/Projects"
	success "Dotfiles linked."
}

# GTK 3 on Wayland reads org.gnome.desktop.interface from dconf when the schema
# exists and ignores settings.ini for those keys; libadwaita and the settings
# portal (dark mode for Electron apps, LibreWolf) read color-scheme from the
# same place. Needs the user D-Bus socket, present on any systemd login.
step_theme() {
	local iface=org.gnome.desktop.interface
	gsettings set "$iface" gtk-theme adw-gtk3-dark
	gsettings set "$iface" color-scheme prefer-dark
	gsettings set "$iface" font-name 'Adwaita Sans 10'
	gsettings set "$iface" monospace-font-name 'JetBrainsMono Nerd Font Mono 10'
	success "GTK theme set (adw-gtk3-dark, prefer-dark); Qt follows via QT_QPA_PLATFORMTHEME=qt6ct from .zprofile."
}

# gpg-agent runs from gnupg's static user sockets (gpg-agent.socket,
# gpg-agent-ssh.socket: wanted by sockets.target, nothing to enable), under the
# systemd user environment qs-session imports (WAYLAND_DISPLAY, qt6ct → pinentry-qt).
# USB layout:
#   keys/gpg/ic/public.asc                        YubiKey identity, public only
#   keys/gpg/{pb,gx}/{public,secret-keys}.asc     on-disk identities
#   keys/ssh/id_ed25519_{pb,gx}[.pub]
_keys_import() {
	local usb="$1" id pub sec k
	for id in pb ic gx; do
		pub="$usb/keys/gpg/$id/public.asc"
		if [[ -f "$pub" ]]; then
			gpg --import "$pub"
			gpg --with-colons --show-keys "$pub" | # primary fpr only; read to the end, an early exit is SIGPIPE for gpg under pipefail
				awk -F: '/^fpr:/ && !f {print $10":6:"; f=1}' | gpg --import-ownertrust
			success "Imported public key: $id"
		else
			warn "No public key for $id at $pub"
		fi
		sec="$usb/keys/gpg/$id/secret-keys.asc"
		if [[ -f "$sec" ]]; then
			gpg --import "$sec" # prompts passphrase
			success "Imported secret key: $id"
		fi
	done

	for k in id_ed25519_pb id_ed25519_gx; do
		if [[ -f "$usb/keys/ssh/$k" ]]; then
			install -m 600 "$usb/keys/ssh/$k" "$HOME/.ssh/$k"
			[[ -f "$usb/keys/ssh/$k.pub" ]] && install -m 644 "$usb/keys/ssh/$k.pub" "$HOME/.ssh/$k.pub"
			success "Installed SSH key: $k"
		else
			warn "No SSH key at $usb/keys/ssh/$k"
		fi
	done
}

# GitHub's host keys as api.github.com/meta lists them: ed25519, pinned here,
# ecdsa and rsa (ed25519 alone is enough). ssh accepts any known_hosts line
# that matches, so a github.com key outside these three (one GitHub rotated
# out, as its RSA key in 2023) goes: ssh-keygen -R drops every plain line
# naming github.com, other hosts on a shared line or pattern with it, keeps
# @revoked and @cert-authority lines and the old file as known_hosts.old. It
# refuses a file with one invalid line for any host, which ssh reads past:
# the step stops. A @cert-authority line covering github.com is named (every
# host certificate its CA signs passes as GitHub). With the ed25519 key in
# (after a newline if a hand edit left the last line open), the first
# connection, the opencode clone, asks nothing. -f: ssh-keygen takes ~ from
# passwd, not $HOME. Only this file is checked: ssh also reads
# ~/.ssh/known_hosts2 and /etc/ssh/ssh_known_hosts{,2}, which a fresh install
# lacks.
_pin_github_host_key() {
	local kh="$HOME/.ssh/known_hosts" fp fps unknown=()
	local ed=SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU
	mapfile -t fps < <(ssh-keygen -l -F github.com -f "$kh" 2>/dev/null | awk '/^#/ {m = $7; next} (m == "" || m == "CA") && !seen[m $3]++ {print (m == "CA" ? "CA:" : "") $3}')
	for fp in "${fps[@]}"; do
		case "$fp" in
		"$ed" | SHA256:p2QAMXNIC1TJYWeIOttrVc98/R1BUFWu3/LiyKgUfQM | SHA256:uNiVztksCsDhcc0u9e8BujQXVUpKZIDTMczCvj3tD2s) ;;
		CA:*) warn "A @cert-authority line in ~/.ssh/known_hosts covers github.com (${fp#CA:}): every host certificate that CA signs passes as GitHub, pin or not. Delete the line unless you put it there for that." ;;
		*) unknown+=("$fp") ;;
		esac
	done
	if ((${#unknown[@]})); then
		warn "~/.ssh/known_hosts trusts keys for github.com that GitHub does not publish (api.github.com/meta): ${unknown[*]}. Removing every plain line naming github.com (ssh-keygen -R; other hosts on a shared line or pattern go with it; the old file stays as ~/.ssh/known_hosts.old)."
		if ! ssh-keygen -q -R github.com -f "$kh" >/dev/null; then
			err "ssh-keygen -R refused ~/.ssh/known_hosts, nothing changed: it rejects the whole file over one invalid line for any host (named above; an ssh-dss key on OpenSSH 10, a cut-off line), which ssh itself reads past. Delete that line, then post-install.sh --redo keys."
			return 1
		fi
		fps=()
	fi
	if [[ " ${fps[*]} " == *" $ed "* ]]; then
		return 0
	fi
	if [[ -s "$kh" && -n "$(tail -c1 "$kh")" ]]; then echo >>"$kh"; fi
	printf '%s\n' 'github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl' >>"$kh"
	success "Pinned GitHub's host key in ~/.ssh/known_hosts."
}

step_keys() {
	# Stock pcscd.service runs --auto-exit: pcscd quits 60 s after its last
	# client lets go, and the pcsc-lite client inside the still running
	# scdaemon then fails every reader scan against a fresh daemon whose
	# reader table is smaller than the one it cached, grows only (YUBIKEY.md,
	# Recovery). Resident pcscd instead; try-restart for --redo.
	sudo install -D -o root -g root -m 644 /dev/stdin /etc/systemd/system/pcscd.service.d/override.conf <<-'EOF'
		# Written by post-install.sh (keys).
		[Service]
		ExecStart=
		ExecStart=/usr/bin/pcscd --foreground $PCSCD_ARGS
	EOF
	sudo systemctl daemon-reload
	sudo systemctl enable --now pcscd.socket
	sudo systemctl try-restart pcscd.service
	GPG_TTY="$(tty)"
	export GPG_TTY # pinentry-qt falls back to curses here, needs the tty

	mkdir -p "$HOME/.gnupg"
	chmod 700 "$HOME/.gnupg"
	cat >"$HOME/.gnupg/scdaemon.conf" <<'EOF'
disable-ccid
pcsc-shared
EOF
	cat >"$HOME/.gnupg/gpg-agent.conf" <<'EOF'
pinentry-program /usr/bin/pinentry-qt
enable-ssh-support
default-cache-ttl 604800
max-cache-ttl 604800
EOF
	gpgconf --kill gpg-agent # pick up new config before imports

	mkdir -p "$HOME/.ssh"
	chmod 700 "$HOME/.ssh"

	# "s" at the USB prompt skips the import only; the card export, ~/.ssh/config
	# and the remote still happen, and the step stays open for the import.
	local usb rc=0
	usb="$(mount_usb "the key import (the one with keys/gpg and keys/ssh, README Step 2)" keys/)" || rc=$?
	case "$rc" in
	0)
		_keys_import "$usb"
		umount_usb
		;;
	1) todo "Key import skipped (USB): post-install.sh --redo keys with the key stick and a YubiKey." ;;
	*)
		err "USB mount failed - fix the stick, then: post-install.sh --redo keys"
		return 1
		;;
	esac

	pause "Insert a YubiKey, then Enter"
	gpg --card-status || warn "Card not seen - check pcscd / scdaemon.conf."

	SSH_AUTH_SOCK="$(gpgconf --list-dirs agent-ssh-socket)"
	export SSH_AUTH_SOCK
	gpg-connect-agent updatestartuptty /bye >/dev/null || true

	# Written only when the card answered: a redo without the key must not empty the file.
	local cardkey
	cardkey="$(ssh-add -L 2>/dev/null | grep -i 'cardno:' || true)"
	if [[ -n "$cardkey" ]]; then
		printf '%s\n' "$cardkey" >"$HOME/.ssh/id_ed25519_ic_yubikey.pub"
		chmod 644 "$HOME/.ssh/id_ed25519_ic_yubikey.pub"
		success "Exported YubiKey SSH public key."
	else
		todo "No card SSH key (YubiKey not seen): post-install.sh --redo keys with a YubiKey and the key stick."
	fi

	cat >"$HOME/.ssh/config" <<'EOF'
Host pb
	HostName github.com
	User git
	IdentityFile ~/.ssh/id_ed25519_pb
	IdentitiesOnly yes

Host ic
	HostName github.com
	User git
	IdentityFile ~/.ssh/id_ed25519_ic_yubikey.pub
	IdentitiesOnly yes

Host gx
	HostName github.com
	User git
	IdentityFile ~/.ssh/id_ed25519_gx
	IdentitiesOnly yes
EOF
	chmod 600 "$HOME/.ssh/config"
	success "Wrote ~/.ssh/config (pb / ic / gx)."
	_pin_github_host_key

	git -C "$DOTFILES" remote set-url origin "$REPO_SSH" || true
	success "Keys wired."
}

# OpenCode from its v2 installer (the 1.x one at /install refuses 2.x) into
# ~/.opencode/bin, which .zshenv puts on PATH in every shell started after:
# --no-modify-path, or the installer appends a PATH line to the first zsh
# startup file it finds, here always one of the repo's. Downloaded, then run,
# so a cut-off script never runs half. The config comes first: the
# opencode-python repo, cloned over SSH with the pb key (keys step) as the
# real ~/.config/opencode (its file watching does not follow symlinks) and
# linked as ~/projects/opencode. Every opencode start creates that directory
# (--version an empty one, removed here; the TUI puts service.json in it, and
# git clones into an empty directory only), so nothing installs before the
# clone: no clone (no pb key yet), no install, and the step stays open.
step_opencode() {
	local oc="$HOME/.opencode/bin/opencode" cfg="$XDG_CONFIG_HOME/opencode" origin tmp
	rmdir "$cfg" 2>/dev/null || true
	if [[ -d "$cfg/.git" && ! -L "$cfg" ]]; then
		origin="$(git -C "$cfg" remote get-url origin 2>/dev/null || true)"
		if [[ "$origin" != "$OPENCODE_REPO" ]]; then
			warn "$cfg is a checkout of ${origin:-a repo without origin}, not $OPENCODE_REPO - kept as it is."
		fi
		success "$cfg is a checkout already."
	elif [[ -e "$cfg" || -L "$cfg" ]]; then
		err "$cfg is in the way (no checkout, or a symlink where OpenCode wants the real directory) - move it away first, then post-install.sh --redo opencode"
		return 1
	elif ! git clone "$OPENCODE_REPO" "$cfg"; then
		rm -rf -- "$cfg" # nothing was there before: a failed checkout leaves .git and half a tree
		todo "opencode config not cloned (git's error above; usually the pb SSH key from the keys step is missing), so opencode is not installed yet: post-install.sh again, or --redo opencode."
		return 0
	fi
	link "$cfg" "$HOME/projects/opencode"

	if [[ -x "$oc" ]]; then
		echo "opencode already installed"
		return 0
	fi
	tmp="$(mktemp)"
	curl --proto '=https' --tlsv1.2 -fsSL -o "$tmp" https://opencode.ai/v2/install
	bash "$tmp" --no-modify-path
	rm -f "$tmp"
	info "opencode is on PATH in every shell started from now on (.zshenv); exec zsh in one already open."
}

# One SMB share as a pair of systemd units, mounted on first access and
# unmounted after five idle minutes: boot and login never wait for the NAS,
# sleep finds nothing mounted, the next cd remounts, and while something holds
# it open the kernel cifs client reconnects by itself (soft is its default).
# Native units, not fstab x-systemd.* options: the generator would write the
# same two units to /run from a longer line. The password lives in
# /etc/credstore (0600 root) and reaches mount.cifs through LoadCredential=,
# so neither the unit file nor a process list carries it; in this script it
# is expanded only inside a heredoc body and tested as ${pass:+x}, the two
# forms a DEBUG=1 trace does not print. LAN names do not resolve on this box
# (resolved sends every name to Quad9), hence the IP. Four tries; port 445 is
# probed first so a typo gets a plain message instead of the mount journal.
# Another --redo smb adds a second share or, on the same path, replaces one.
step_smb() {
	confirm "Mount an SMB share (NAS)?" || {
		info "Skipped - post-install.sh --redo smb adds one later."
		return 0
	}
	sudo pacman -S --needed --noconfirm cifs-utils
	local host="" share="" user="$USER" target="$HOME/nas" pass
	local unit="" cred="" new since try
	for try in 1 2 3 4; do
		_ask host "NAS host (IP)" "$host"
		while :; do
			_ask share "Share (exported name, not a path)" "$share"
			while [[ "$share" == /* ]]; do share="${share#/}"; done
			[[ -n "$share" ]] && break
		done
		_ask user "User" "$user"
		pass=""
		while [[ -z "${pass:+x}" ]]; do
			printf '%s>>>%s Password: ' "$(_c 5)" "$(_r)" >/dev/tty
			IFS= read -rs pass </dev/tty
			printf '\n' >/dev/tty
		done
		while :; do
			_ask target "Mount path" "$target"
			target="${target/#\~\//$HOME/}"
			while [[ "$target" == */ ]]; do target="${target%/}"; done
			[[ "$target" == /?* && "$target" != "$HOME" ]] && break
			warn "Mount path must be absolute, neither / nor $HOME."
		done
		if ! timeout 3 bash -c "exec 3<>/dev/tcp/\$1/445" _ "$host" 2>/dev/null; then
			warn "Nothing answers on $host:445."
			continue
		fi
		new="$(systemd-escape -p "$target")"
		[[ -z "$unit" || "$unit" == "$new" ]] || _smb_remove "$unit" "$cred"
		unit="$new"
		cred="smb-${unit//\\/}" # a - in the path escapes to \x2d; LoadCredential= would drop the backslash
		sudo install -D -o root -g root -m 600 /dev/stdin "/etc/credstore/$cred" <<-EOF
			username=$user
			password=$pass
		EOF
		_smb_units "$unit" "$cred" "//$host/$share" "$target"
		mkdir -p "$target" 2>/dev/null || sudo mkdir -p "$target"
		sudo systemctl daemon-reload
		sudo systemctl enable "$unit.automount"
		sudo systemctl stop "$unit.mount" 2>/dev/null || true # a --redo must not pass on the old session
		since=$(date +%s)
		sudo systemctl restart "$unit.automount"
		ls "$target" >/dev/null 2>&1 || true # triggers the mount; the proof is findmnt
		if findmnt -t cifs -n "$target" >/dev/null; then
			success "Mounted $(findmnt -t cifs -no SOURCE "$target") on $target."
			return 0
		fi
		warn "Mount failed (try $try of 4):"
		sudo journalctl -u "$unit.mount" --since "@$since" -o cat --no-pager 2>/dev/null |
			grep -v 'Refer to the\|Mount process exited\|Failed with result' >&2 || true
	done
	[[ -z "$unit" ]] || _smb_remove "$unit" "$cred"
	err "Giving up after four tries - post-install.sh --redo smb"
	return 1
}

# _smb_units UNIT CRED WHAT WHERE: the mount and the automount that triggers it.
_smb_units() {
	local unit="$1" cred="$2" what="$3" where="$4"
	sudo install -D -o root -g root -m 644 /dev/stdin "/etc/systemd/system/$unit.mount" <<-EOF
		# Written by post-install.sh (smb).
		[Unit]
		Description=$what

		[Mount]
		What=$what
		Where=$where
		Type=cifs
		# echo_interval: a held-open share whose NAS went silent blocks the shell
		# for 3 intervals before soft returns an error, 187 s at the default 60
		Options=credentials=%d/$cred,uid=$(id -u),gid=$(id -g),file_mode=0644,dir_mode=0755,echo_interval=15
		LoadCredential=$cred
		# shutdown with the NAS gone: detach instead of waiting on it
		LazyUnmount=yes
	EOF
	sudo install -D -o root -g root -m 644 /dev/stdin "/etc/systemd/system/$unit.automount" <<-EOF
		# Written by post-install.sh (smb).
		[Unit]
		Description=$what on demand

		[Automount]
		Where=$where
		TimeoutIdleSec=300

		[Install]
		WantedBy=multi-user.target
	EOF
}

# _smb_remove UNIT CRED: unit pair and credential, after a path change mid-step
# or the last failed try. Automount first, so nothing re-triggers the mount.
_smb_remove() {
	sudo systemctl disable --now "$1.automount" 2>/dev/null || true
	sudo systemctl stop "$1.mount" 2>/dev/null || true
	sudo rm -f "/etc/systemd/system/$1.mount" "/etc/systemd/system/$1.automount" "/etc/credstore/$2"
	sudo systemctl daemon-reload
	sudo systemctl reset-failed "$1.mount" 2>/dev/null || true
	sudo rmdir --ignore-fail-on-non-empty "$(systemd-escape -pu "$1")" 2>/dev/null || true # the mount point made above, if still empty
}

# Recovery stick (README, Recovery stick): a Ventoy stick signed with this
# machine's db key boots with Secure Boot on. A reinstall makes new keys, so
# the stick signed for the last install fails Secure Boot afterwards: its
# VTOYEFI partition is written again from Ventoy's stock image (one signature
# on top of the old would be a fourth) and the two files shim reads get this
# key's signature. The ISOs on the first partition stay. Optional like smb; a
# stick skipped at the prompt leaves the step open. The download comes first,
# before anyone has to hold a stick for a connection that may be down.
step_ventoy() {
	confirm "Sign the Ventoy recovery stick with this install's Secure Boot key?" || {
		info "Skipped - post-install.sh --redo ventoy signs it later."
		return 0
	}
	_ventoy_fetch
	local part
	printf '%s>>>%s Insert the Ventoy stick (its ISOs stay)\n' "$(_c 5)" "$(_r)" >/dev/tty
	part="$(_usb_pick _ventoy_list)" || {
		todo "Recovery stick not signed (no stick): post-install.sh --redo ventoy with the Ventoy stick."
		return 0
	}
	_ventoy_write "$part"
	_ventoy_sign "$part"
	umount_usb
}

# The release tarball into a fresh /tmp directory (tmpfs: gone by the next
# boot), sha256 pinned, then the stock VTOYEFI image out of it. A cut-off or
# foreign download fails the checksum and nothing is written anywhere.
VENTOY_DIR=""
_ventoy_fetch() {
	local name="ventoy-${VENTOY_VERSION}-linux.tar.gz" tar
	VENTOY_DIR="$(mktemp -d /tmp/ventoy.XXXXXX)"
	tar="$VENTOY_DIR/$name"
	curl --proto '=https' --tlsv1.2 -fsSL -o "$tar" "https://github.com/ventoy/Ventoy/releases/download/v${VENTOY_VERSION}/${name}"
	echo "$VENTOY_SHA256  $tar" | sha256sum -c
	tar xf "$tar" -C "$VENTOY_DIR"
	xz -dc "$VENTOY_DIR/ventoy-${VENTOY_VERSION}/ventoy/ventoy.disk.img.xz" >"$VENTOY_DIR/vtoyefi.img"
}

# The VTOYEFI partitions of the removable disks, numbered with their disk, to
# the terminal; their paths to stdout. The one partition _usb_list leaves out:
# here it is the target.
_ventoy_list() {
	local line NAME SIZE FSTYPE LABEL HOTPLUG TYPE PKNAME disk n=0
	udevadm settle -t 3 || true
	printf 'Ventoy sticks:\n' >/dev/tty
	while IFS= read -r line; do
		eval "$line" # lsblk -P: shell-quoted key="value" pairs
		[[ "$HOTPLUG" == 1 && "$TYPE" == part && "$LABEL" == VTOYEFI ]] || continue
		disk="$(lsblk -dno SIZE,VENDOR,MODEL "$PKNAME" | tr -s ' ')"
		printf '  %d) %s  %s  %s  (on %s %s)\n' $((++n)) "$NAME" "$SIZE" "$LABEL" "$PKNAME" "$disk" >/dev/tty
		printf '%s\n' "$NAME"
	done < <(lsblk -Ppo NAME,SIZE,FSTYPE,LABEL,HOTPLUG,TYPE,PKNAME)
	((n)) || printf '  (none found)\n' >/dev/tty
}

# VTOYEFI written again from the image and compared. The stick has to carry
# the image's Ventoy version (grub/grub.cfg names it): the UEFI chain lives on
# that partition alone, but the boot code in the disk's first sectors is the
# installer's, so another version is a Ventoy2Disk.sh -u first, which rewrites
# both. Everything of the stick is unmounted before the write (udisks mounts
# under /run/media).
_ventoy_write() {
	local part="$1" img="$VENTOY_DIR/vtoyefi.img" disk mp version
	disk="/dev/$(lsblk -no PKNAME "$part")"
	while IFS= read -r mp; do
		[[ -z "$mp" ]] || sudo umount "$mp"
	done < <(lsblk -no MOUNTPOINTS "$disk")
	_usb_mount "$part"
	version="$(sed -n 's/^set VENTOY_VERSION="\([^"]*\)".*/\1/p' "$USB_MNT/grub/grub.cfg" 2>/dev/null || true)" # no file = no version, refused below
	sudo umount "$USB_MNT"
	[[ "$version" == "$VENTOY_VERSION" ]] || {
		err "$part carries Ventoy ${version:-of unknown version}, the image here is $VENTOY_VERSION: cd $VENTOY_DIR/ventoy-$VENTOY_VERSION && sudo sh Ventoy2Disk.sh -u $disk (the ISOs stay; the script insists on its own directory), then post-install.sh --redo ventoy."
		return 1
	}
	[[ "$(lsblk -bno SIZE "$part")" == "$(stat -c %s "$img")" ]] || {
		err "$part is not the image's size ($(stat -c %s "$img") bytes): not a VTOYEFI partition as Ventoy2Disk.sh makes it."
		return 1
	}
	sudo dd if="$img" of="$part" bs=1M conv=fsync status=none
	sudo cmp "$part" "$img"
	success "VTOYEFI on $part written from the stock $VENTOY_VERSION image."
}

# shim (BOOTX64.EFI, Microsoft-signed twice) and Ventoy's loader (fbx64.efi)
# get this machine's db signature; grubx64_real.efi is hash-checked by that
# loader and stays as it is. sbctl sign without -s: the stick never enters
# sbctl's file list, the pacman hook never looks for it. verify is landlocked
# to the ESP, sign is not. Each file has to read "is signed" (verify exits 0
# for an unsigned file, as in _check_secure_boot).
_ventoy_sign() {
	local part="$1" f out rc=0
	local files=("$USB_MNT/EFI/BOOT/BOOTX64.EFI" "$USB_MNT/EFI/BOOT/fbx64.efi")
	_usb_mount "$part"
	for f in "${files[@]}"; do
		sudo sbctl sign "$f"
	done
	out="$(sudo sbctl --disable-landlock verify "${files[@]}" 2>&1)" || rc=$?
	printf '%s\n' "$out"
	for f in "${files[@]}"; do
		[[ $rc -eq 0 && "$out" == *"$f is signed"* ]] || {
			err "$f did not verify as signed by this machine's key (above); the stick holds the stock, unsigned VTOYEFI now: fix the cause, then post-install.sh --redo ventoy."
			umount_usb
			return 1
		}
	done
	success "Recovery stick signed: F12 → the USB entry → Ventoy's menu, Secure Boot on."
}

do_list() {
	local entry name
	for entry in "${STEPS[@]}"; do
		name="${entry%%:*}"
		if is_done "$name"; then
			printf '  [x] %s\n' "$name"
		else
			printf '  [ ] %s\n' "$name"
			_todo_reasons "$name"
		fi
	done
}

# --- entry -----------------------------------------------------------------

main() {
	mkdir -p "$DONE_DIR" "$TODO_DIR"
	: >>"$LOG_FILE"
	sudo_keepalive

	local entry name fn
	for entry in "${STEPS[@]}"; do
		name="${entry%%:*}"
		fn="${entry##*:}"
		if is_done "$name"; then
			info "skip $name (done)"
			continue
		fi
		run_step "$name" "$fn"
		finish_step "$name"
	done
	banner "Done"
	cat <<'EOF'

  Reboot → unlock LUKS (FIDO2 PIN + touch) → TTY1: touch the key, or unplug it and type the password → Sway.
  Re-run a step:  post-install.sh --redo <step>

EOF
	_print_todos
}

redo_one() {
	local target="$1" entry name fn
	for entry in "${STEPS[@]}"; do
		name="${entry%%:*}"
		fn="${entry##*:}"
		if [[ "$name" == "$target" ]]; then
			mkdir -p "$DONE_DIR" "$TODO_DIR"
			: >>"$LOG_FILE"
			sudo_keepalive
			rm -f "$DONE_DIR/$name"
			run_step "$name" "$fn"
			finish_step "$name"
			return 0
		fi
	done
	err "Unknown step: $target (see --list)"
	exit 1
}

[[ $EUID -ne 0 ]] || {
	err "Run as your user, not root: the steps write into \$HOME and call sudo where needed."
	exit 1
}

case "${1:-}" in
--list) do_list ;;
--redo)
	[[ -n "${2:-}" ]] || {
		err "--redo needs a step name"
		exit 1
	}
	redo_one "$2"
	;;
"") main ;;
*)
	err "Unknown argument: $1"
	exit 1
	;;
esac
