#!/usr/bin/env bash
# irq-affinity.sh - Give the GPU, USB and NIC IRQs their own physical core for low-latency gaming.
# Usage: irq-affinity.sh apply|status   (apply needs root)
# Layout for an i9-9900K, where cpuN and cpuN+8 are SMT siblings (left without IRQs):
#   CPU1: nvidia    CPU2: USB (mouse, keyboard)    CPU3: wired NIC    CPU0: every other movable IRQ
# Kernel-managed IRQs (nvme queues) and per-CPU IRQs reject writes and stay as they are.
# etc/systemd/system/irq-affinity.service runs a root-owned copy, never this user-writable file:
#   sudo install -o root -g root -m 0755 irq-affinity.sh /usr/local/bin/irq-affinity
# irq_names cannot fail, so set -e being off inside $(...) does not matter.
# shellcheck disable=SC2311
set -euo pipefail

readonly HK_CPU=0 GPU_CPU=1 USB_CPU=2 NIC_CPU=3
readonly IRQ_ROOT=/proc/irq INTERRUPTS=/proc/interrupts

die() {
  printf '\e[31mERROR: %s\e[0m\n' "$*" >&2
  exit 1
}
log() { printf '\e[34mINFO: %s\e[0m\n' "$*"; }
warn() { printf '\e[33mWARN: %s\e[0m\n' "$*" >&2; }

# Handler names are the subdirectories of /proc/irq/N; empty when nothing is attached.
irq_names() {
  local d names=()
  for d in "$1"/*/; do
    [[ -d ${d} ]] || continue
    d=${d%/}
    names+=("${d##*/}")
  done
  local IFS=,
  printf '%s' "${names[*]}"
}

# The NIC IRQ only exists once the link is brought up, which can be after this unit starts at boot.
wait_for_nic() {
  local i
  compgen -G '/sys/class/net/enp*' > /dev/null || return 0
  for ((i = 0; i < 30; i++)); do
    compgen -G "${IRQ_ROOT}/*/enp*" > /dev/null && return 0
    sleep 1
  done
  warn "no NIC IRQ after 30s; it will start on CPU${HK_CPU}"
}

apply() {
  [[ -w ${IRQ_ROOT}/default_smp_affinity ]] || die "apply needs root"
  local dir irq names cpu old mask skipped=0

  wait_for_nic

  # IRQs allocated later start on the housekeeping CPU.
  printf -v mask '%x' $((1 << HK_CPU))
  printf '%s\n' "${mask}" > "${IRQ_ROOT}/default_smp_affinity"

  for dir in "${IRQ_ROOT}"/[0-9]*; do
    irq=${dir##*/}
    names=$(irq_names "${dir}")
    [[ -n ${names} ]] || continue
    case ${names} in
      nvidia*) cpu=${GPU_CPU} ;;
      xhci_hcd*) cpu=${USB_CPU} ;;
      enp*) cpu=${NIC_CPU} ;;
      *) cpu=${HK_CPU} ;;
    esac
    old=$(< "${dir}/smp_affinity_list")
    [[ ${old} == "${cpu}" ]] && continue
    if { printf '%s\n' "${cpu}" > "${dir}/smp_affinity_list"; } 2> /dev/null; then
      log "irq ${irq} (${names}): ${old} -> ${cpu}"
    elif ((cpu != HK_CPU)); then
      warn "irq ${irq} (${names}): could not move to CPU${cpu}"
    else
      skipped=$((skipped + 1))
    fi
  done
  log "${skipped} fixed IRQs left unchanged"
}

status() {
  local -A count=()
  local dir irq names total eff
  while read -r irq total; do
    count[${irq}]=${total}
  done < <(awk 'NR == 1 {n = NF; next}
    $1 ~ /^[0-9]+:$/ {s = 0; for (i = 2; i <= n + 1; i++) s += $i; print $1 + 0, s}' "${INTERRUPTS}")

  printf '%-4s %-28s %-8s %-4s %s\n' IRQ NAME AFFINITY EFF COUNT
  for dir in "${IRQ_ROOT}"/[0-9]*; do
    irq=${dir##*/}
    names=$(irq_names "${dir}")
    [[ -n ${names} ]] || continue
    eff=-
    [[ -r ${dir}/effective_affinity_list ]] && eff=$(< "${dir}/effective_affinity_list")
    printf '%-4s %-28s %-8s %-4s %s\n' "${irq}" "${names}" "$(< "${dir}/smp_affinity_list")" \
      "${eff}" "${count[${irq}]:-0}"
  done | sort -n
}

case ${1:-} in
  apply) apply ;;
  status) status ;;
  *) die "usage: ${0##*/} apply|status" ;;
esac
