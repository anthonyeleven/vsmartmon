#!/bin/bash
#
# vsmartmon.sh
# Copyright 2026 Voleon
# Derived from smartmon.sh from prometheus-community/node-exporter-textfile-collector-scripts
# (Apache License 2.0), which was informed by Samuel Behan's 2012 collectd smartmon script.
# Substantially modified and extended; see repository history.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0
# Unless required by applicable law or agreed to in writing, software distributed
# under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
# CONDITIONS OF ANY KIND, either express or implied.
#
# The header notice of the upstream smartmon.sh, kept as it reads there:
#
#   Script informed by the collectd monitoring script for smartmontools (using smartctl)
#   by Samuel B. <samuel_._behan_(at)_dob_._sk> (c) 2012
#   source at: http://devel.dob.sk/collectd-scripts/

# vsmartmon.sh: drive health metrics for the Prometheus node_exporter textfile collector.
#
# Covers SATA, SAS, and NVMe drives, including drives behind LSI/Broadcom MegaRAID
# controllers. Writes Prometheus text format to stdout; a wrapper run from cron
# stages the output into the textfile directory (see README.md).
#
# Most of the work is normalization. smartctl passes through whatever each vendor
# implements, and vendors disagree:
#   * SATA SSDs report wear under many attribute names and IDs. Each name that
#     smartmontools' drive database uses for a percentage of rated life is mapped
#     onto NVMe's percentage_used (0 = new, counts up); see normalize_wear_awk.
#   * Serial numbers are uppercased, so every series for a drive carries the same
#     serial_number whatever the transport.
#   * The SCSI inquiry, the ATA model string, and smartmontools' drivedb.h each
#     name vendors and models differently. The SKU table in parse_smartctl_info
#     maps each part number to one vendor, product, capacity, form factor,
#     interface, and rated endurance, so one PromQL query covers a mixed fleet.
#   * Counters that `smartctl -A` does not show are read from log pages directly:
#     sg_logs for SAS, and the OCP and Intel/Solidigm vendor pages for NVMe. See
#     the block comment above read_nvme_log_pages.
#
# The overall SMART health verdict is exported too, but it seldom changes before a
# drive fails. Alert on the counters and their trends.
#
# For each ATA attribute only the normalized VALUE and the RAW columns are exported, and
# for a wear attribute only percentage_used. WORST and THRESH would add thousands of
# series for little benefit.
#
# `vsmartmon.sh --self-test` checks the SKU table and the parsers; see SELF-TEST below.
#
# Derived from smartmon.sh in prometheus-community/node-exporter-textfile-collector-scripts
# (Apache License 2.0), itself informed by the collectd monitoring script for
# smartmontools by Samuel B. <samuel_._behan_(at)_dob_._sk> (c) 2012,
# http://devel.dob.sk/collectd-scripts/.

parse_smartctl_attributes_awk="$(
  cat <<'SMARTCTLAWK'
$1 ~ /^ *[0-9]+$/ && $2 ~ /^[a-zA-Z0-9_-]+$/ {
  gsub(/-/, "_");
  name = tolower($2)
  if (name == "percentage_used") {
    printf "percentage_used{%s,smart_id=\"%s\"} %d\n", labels, $1, $4
    next
  }
  printf "%s_value{%s,smart_id=\"%s\"} %d\n", name, labels, $1, $4
  printf "%s_raw{%s,smart_id=\"%s\"} %e\n", name, labels, $1, $10
}
SMARTCTLAWK
)"

# Normalize the vendor-specific wear attributes onto NVMe's polarity, so one query covers
# every vendor. NVMe Percentage_Used reports life CONSUMED (0 = new, counts up). The names
# below are the ones smartmontools' drive database uses for a percentage of rated life.
# Every one is converted as (100 - VALUE), whether the name says life remaining or life
# used. The name is only drivedb's label and says nothing reliable about either column:
# VALUE, like every normalized SMART VALUE, starts at 100 and counts down toward THRESH,
# and RAW is the vendor's own. On a Micron 5210 ION, for example,
# Percent_Lifetime_Remain reads VALUE 096 and RAW 4: RAW there is life used.
#
# RAW is not exported for these. It is vendor-defined, and where it means anything it
# repeats the percentage or counts P/E cycles, which Wear_Leveling_Count keeps (below).
#
# A row whose VALUE is not a number gives no percentage_used: smartctl prints --- there
# when drivedb gives the attribute a format such as raw64 that uses the VALUE byte as
# raw data, and 100 - "---" would read as a fully worn drive.
#
# The synthesized row keeps the 10-column layout of a real smartctl attribute row:
# ID NAME FLAG VALUE WORST THRESH TYPE UPDATED WHEN_FAILED RAW, so the parser above
# reads VALUE from $4 as for any other row. The row keeps the drive's real attribute ID
# (233, 202, 231, 177, and so on) as smart_id, which keeps two such attributes on one
# drive in separate series. Renaming also lets names such as Lifetime_Remaining% through
# the parser's name check.
#
# Wear_Leveling_Count (Samsung, ID 177) is the exception. Its VALUE is normalized
# percent remaining like the others, but its RAW is the average P/E cycle count, which
# percentage_used cannot express, so the original row is passed through as well.
# On a Samsung 860 EVO M.2, for example, VALUE is 099 and RAW is 6.
normalize_wear_awk="$(
  cat <<'WEARAWK'
BEGIN {
  split("Media_Wearout_Indicator Percent_Life_Remaining Percent_Lifetime_Remain " \
        "Wear_Leveling_Count SSD_Life_Left SSD_Life_Left_Perc SSD_LifeLeft(0.01%) " \
        "Lifetime_Left Remaining_Lifetime_Perc Lifetime_Remaining% " \
        "Life_Remaining_Percent Perc_Rated_Life_Remain PCT_Life_Remaining " \
        "SSD_Remaining_Life_Perc Remaining_Life Drive_Life_Remaining% " \
        "DriveLife_Remaining% Sys_Percent_Life_Remain Percent_Lifetime_Used " \
        "Perc_Rated_Life_Used Percent_Life_Used Drive_Life_Used% DriveLife_Used%", names, " ")
  for (i in names) wear[names[i]] = 1
}
$2 in wear {
  if ($2 == "Wear_Leveling_Count") print $0
  if ($4 ~ /^[0-9]+$/)
    printf "%s percentage_used %s %s %s %s %s %s %s %s\n", \
           $1, $3, 100 - $4, 100 - $5, 100 - $6, $7, $8, $9, $10
  next
}
{ print $0 }
WEARAWK
)"

# Attributes are selected by smartctl's name rather than by numeric ID. Numeric IDs
# are no more consistent across vendors than the names are.

smartmon_attrs="$(
  cat <<'SMARTMONATTRS'
airflow_temperature_cel
command_timeout
current_pending_sector
end_to_end_error
erase_fail_count
g_sense_error_rate
hardware_ecc_recovered
host_reads_mib
host_reads_32mib
host_writes_mib
host_writes_32mib
load_cycle_count
helium_level
media_wearout_indicator
multi_zone_error_rate
wear_leveling_count
nand_writes_1gib
offline_uncorrectable
percent_life_remaining
percent_lifetime_remain
percentage_used
power_cycle_count
power_off_retract_count
power_on_hours
program_fail_count
raw_read_error_rate
reallocated_event_count
reallocated_sector_ct
reallocate_nand_blk_cnt
reported_uncorrect
sata_downshift_count
seek_error_rate
spin_retry_count
spin_up_time
start_stop_count
temperature_case
temperature_celsius
temperature_internal
total_lbas_read
total_lbas_written
total_host_sector_write
udma_crc_error_count
uncorrectable_error_cnt
unsafe_shutdown_count
workld_host_reads_perc
workld_media_wear_indic
workload_minutes
SMARTMONATTRS
)"
smartmon_attrs="$(echo ${smartmon_attrs} | xargs | tr ' ' '|')"

parse_smartctl_attributes() {
  local disk="$1"
  local disk_type="$2"
  local serial_number="$3"
  local labels="disk=\"${disk}\",type=\"${disk_type}\",serial_number=\"${serial_number}\""
  local vars="$(echo "${smartmon_attrs}" | xargs | tr ' ' '|')"

  # A drive behind a MegaRAID controller is addressed as /dev/bus/N, N being the
  # controller's SCSI host, plus a -d type such as sat+megaraid,3, so the type is what
  # identifies it: use it as the disk label.
  if [[ "${disk}" == /dev/bus/* ]]; then
    disk=${disk_type}
    type=${disk%,*}
    labels="disk=\"${disk}\",type=\"${disk_type}\",serial_number=\"${serial_number}\""
  fi

  # A filter over `smartctl -A` output, in stages:
  #   1. normalize_wear_awk rewrites the SATA wear attributes as percentage_used,
  #      NVMe's polarity;
  #   2. parse_smartctl_attributes_awk turns each attribute row into _value and
  #      _raw samples under the lowercased attribute name, and each wear row into
  #      one percentage_used sample, the name NVMe and SAS drives report wear under;
  #   3. the grep keeps only the attributes listed in smartmon_attrs.

  sed 's/^ \+//g' |
    awk "${normalize_wear_awk}" |
    awk -v labels="${labels}" "${parse_smartctl_attributes_awk}" 2>/dev/null |
    grep -E "(${smartmon_attrs})"
}

parse_smartctl_scsi_attributes() {
  local disk="$1"
  local disk_type="$2"
  local serial_number="$3"
  local labels="disk=\"${disk}\",type=\"${disk_type}\",serial_number=\"${serial_number}\""
  while read line; do
    attr_type="$(echo "${line}" | tr '=' ':' | cut -f1 -d: | sed 's/^ \+//g' | tr ' ' '_')"
    attr_value="$(echo "${line}" | tr '=' ':' | cut -f2 -d: | sed 's/^ \+//g')"
    case "${attr_type}" in
    number_of_hours_powered_up_) power_on="$(echo "${attr_value}" | awk '{ printf "%e\n", $1 }')" ;;
    Current_Drive_Temperature|Temperature_Celsius) temp_cel="$(echo ${attr_value} | cut -f1 -d' ' | awk '{ printf "%e\n", $1 }')" ;;
    Blocks_read_from_cache_and_sent_to_initiator_) lbas_read="$(echo ${attr_value} | awk '{ printf "%e\n", $1 }')" ;;
    Accumulated_start-stop_cycles) power_cycle="$(echo ${attr_value} | awk '{ printf "%e\n", $1 }')" ;;
    Elements_in_grown_defect_list) grown_defects="$(echo ${attr_value} | awk '{ printf "%e\n", $1 }')" ;;
    Percentage_used_endurance_indicator) pct_used="$(echo ${attr_value} | tr -dc '0-9')" ;;
    esac
  done

  if [[ "${disk}" == /dev/bus/* ]]; then
    disk=${disk_type}
    labels="disk=\"${disk}\",type=\"${disk_type}\",serial_number=\"${serial_number}\""
  fi

  # A directly attached SAS SSD gets its endurance from log page 0x11 in
  # read_sas_log_pages. Behind MegaRAID, sg_logs cannot reach the drive, so take
  # smartctl's reading of the same page instead, there only, to avoid a duplicate.
  if [[ "${disk_type}" == megaraid* ]] && [ -n "$pct_used" ]; then
    echo "percentage_used{${labels}} ${pct_used}"
  fi

  [ ! -z "$power_on" ] && echo "power_on_hours_raw_value{${labels},smart_id=\"9\"} ${power_on}"
  [ ! -z "$temp_cel" ] && echo "temperature_celsius{${labels},smart_id=\"194\"} ${temp_cel}"
  [ ! -z "$lbas_read" ] && echo "total_lbas_read_raw_value{${labels},smart_id=\"242\"} ${lbas_read}"
  [ ! -z "$power_cycle" ] && echo "power_cycle_count_raw_value{${labels},smart_id=\"12\"} ${power_cycle}"
  [ ! -z "$grown_defects" ] && echo "grown_defects_count_raw_value{${labels},smart_id=\"12\"} ${grown_defects}"
}

parse_smartctl_nvme_attributes() {
  local disk="$1"
  local disk_type="$2"
  local serial_number="$3"
  local labels="disk=\"${disk}\",type=\"${disk_type}\",serial_number=\"${serial_number}\""
  while read line; do
    attr_type="$(echo "${line}" | tr '=' ':' | cut -f1 -d: | sed 's/^ \+//g' | tr ' ' '_')"
    attr_value="$(echo "${line}" | tr '=' ':' | cut -f2 -d: | sed 's/^ \+//g')"
    case "${attr_type}" in
    Blocks_read_from_cache_and_sent_to_initiator_) lbas_read="$(echo ${attr_value} | awk '{ printf "%e\n", $1 }')" ;;
    Accumulated_start-stop_cycles) power_cycle="$(echo ${attr_value} | awk '{ printf "%e\n", $1 }')" ;;
    Elements_in_grown_defect_list) grown_defects="$(echo ${attr_value} | awk '{ printf "%e\n", $1 }')" ;;
    Unsafe_Shutdowns) unsafe_shutdowns="$(echo "${attr_value}" | tr -dc "0-9" | awk '{ printf "%.0f\n", $1 }')" ;;
    Power_Cycles) power_cycles="$(echo "${attr_value}" | tr -dc "0-9" | awk '{ printf "%.0f\n", $1 }')" ;;
    # tr -dc, NOT awk $1: smartctl prints these with thousands separators ("22,922"),
    # and awk parses "22,922" as the number 22 -- silently reporting a drive with 22,922
    # power-on hours as having 22. Every counter here that can pass 999 strips them.
    Power_On_Hours) power_on="$(echo "${attr_value}" | tr -dc "0-9" | awk '{ printf "%.0f\n", $1 }')" ;;
    Host_Read_Commands) host_read_commands="$(echo "${attr_value}" | tr -dc "0-9" | awk '{printf "%.0f\n", $1 }')" ;;
    Host_Write_Commands) host_write_commands="$(echo "${attr_value}" | tr -dc "0-9" | awk '{printf "%.0f\n", $1 }')" ;;
    # smartctl renders these as e.g. "1,234,567 [632 TB]" -- strip to the raw unit count.
    # One NVMe data unit is 1000 * 512 bytes per the NVMe spec, NOT 1024 * 512.
    Data_Units_Read) data_units_read="$(echo "${attr_value}" | sed 's/\[.*//' | tr -dc "0-9" | awk '{printf "%.0f\n", $1 }')" ;;
    Data_Units_Written) data_units_written="$(echo "${attr_value}" | sed 's/\[.*//' | tr -dc "0-9" | awk '{printf "%.0f\n", $1 }')" ;;
    Controller_Busy_Time) controller_busy_time="$(echo "${attr_value}" | tr -dc "0-9" | awk '{ printf "%.0f\n", $1 }')" ;;
    Error_Information_Log_Entries) error_info_log_entry="$(echo "${attr_value}" | tr -dc "0-9" | awk '{ printf "%.0f\n", $1 }')" ;;
    Temperature|Temperature_Celsius) echo ${attr_value}; temp_cel="$(echo ${attr_value} | awk '{ printf "%d\n", $1 }')" ;;
    # 0-100 so commas cannot occur today, but stripped for consistency with the two above.
    Percentage_Used) percentage_used="$(echo ${attr_value} | tr -dc "0-9" | awk '{ printf "%.0f\n", $1 }')" ;;
    Available_Spare) available_spare="$(echo ${attr_value} | awk '{ printf "%d\n", $1 }')" ;;
    Available_Spare_Threshold) available_spare_threshold="$(echo ${attr_value} | awk '{ printf "%d\n", $1 }')" ;;
    Media_and_Data_Integrity_Errors) media_and_data_integrity_errors="$(echo "${attr_value}" | tr -dc "0-9" | awk '{ printf "%.0f\n", $1 }')" ;;
    esac
  done

  # Behind MegaRAID, label the disk by its -d type, e.g. sat+megaraid,3
  if [[ "${disk}" == /dev/bus/* ]]; then
    disk=${disk_type}
    labels="disk=\"${disk}\",type=\"${disk_type}\",serial_number=\"${serial_number}\""
  fi

  [ ! -z "$power_on" ] && echo "power_on_hours_raw_value{${labels},smart_id=\"9\"} ${power_on}"
  [ ! -z "$temp_cel" ] && echo "temperature_celsius_raw_value{${labels},smart_id=\"194\"} ${temp_cel}"
  [ ! -z "$lbas_read" ] && echo "total_lbas_read_raw_value{${labels},smart_id=\"242\"} ${lbas_read}"
  [ ! -z "$power_cycles" ] && echo "power_cycles_count_raw_value{${labels},smart_id=\"255\"} ${power_cycles}"
  [ ! -z "$unsafe_shutdowns" ] && echo "unsafe_shutdowns_count_raw_value{${labels},smart_id=\"255\"} ${unsafe_shutdowns}"
  [ ! -z "$grown_defects" ] && echo "grown_defects_count_raw_value{${labels},smart_id=\"12\"} ${grown_defects}"
  [ ! -z "$percentage_used" ] && echo "percentage_used{${labels},smart_id=\"255\"} ${percentage_used}"
  [ ! -z "$error_info_log_entry" ] && echo "error_information_log_entries_raw_value{${labels},smart_id=\"255\"} ${error_info_log_entry}"
  [ ! -z "$host_read_commands" ] && echo "host_read_commands_raw_value{${labels},smart_id=\"255\"} ${host_read_commands}"
  [ ! -z "$host_write_commands" ] && echo "host_write_commands_raw_value{${labels},smart_id=\"255\"} ${host_write_commands}"
  [ ! -z "$controller_busy_time" ] && echo "controller_busy_time_raw_value{${labels},smart_id=\"255\"} ${controller_busy_time}"
  [ ! -z "$available_spare" ] && echo "available_spare_raw_value{${labels},smart_id=\"255\"} ${available_spare}"
  [ ! -z "$available_spare_threshold" ] && echo "available_spare_threshold{${labels},smart_id=\"255\"} ${available_spare_threshold}"
  [ ! -z "$media_and_data_integrity_errors" ] && echo "media_and_data_integrity_errors_count_raw_value{${labels},smart_id=\"255\"} ${media_and_data_integrity_errors}"
  # Host writes in bytes. One NVMe data unit == 1000 * 512 bytes (NVMe spec), so this is
  # directly comparable to a datasheet TBW figure, which is also decimal.
  [ ! -z "$data_units_written" ] && echo "data_units_written_raw_value{${labels},smart_id=\"246\"} ${data_units_written}"
  [ ! -z "$data_units_read" ] && echo "data_units_read_raw_value{${labels},smart_id=\"242\"} ${data_units_read}"
  [ ! -z "$data_units_written" ] && echo "host_bytes_written{${labels}} $(awk -v u="${data_units_written}" 'BEGIN{printf "%.0f", u*512*1000}')"
}

# =====================================================================================
# EXTENDED LOG PAGES -- what we read, why, and why it is gated
# =====================================================================================
#
# WHY THIS EXISTS
# The base NVMe SMART page (log 0x02, what `smartctl -A` shows) cannot distinguish
# defect-driven block retirement from ordinary wear. A drive can retire thousands of
# NAND blocks, where its healthy peers of the same model retire a few dozen at most,
# while reporting percentage_used of 0-2% and zero program/erase failures. Every
# wear-based signal reads such a drive as healthy, even one doing tens of millions of
# XOR parity recoveries while carrying live data. An alert on
# bad_user_nand_blocks > 100 catches it.
#
# THE GATE IS LOAD-BEARING, NOT COSMETIC
# Probing an UNSUPPORTED NVMe log page permanently increments num_err_log_entries. An
# ungated sweep would irreversibly corrupt that counter on every drive without the page,
# and we export it to track real drive errors. So there are two gates, and BOTH must pass:
#   1. a per-model `ocp=1` flag in the SKU table -- we do not probe models we have not
#      verified. Default is unset, i.e. do not probe.
#   2. a runtime GUID check at offset 0x1F0. Some Intel/Solidigm parts (P4510, P5510)
#      return a full 512-byte buffer with NO GUID; that must read as "unsupported", not
#      as a page full of zeroed counters. Accept BOTH byte orders -- the P5430 return
#      c5af1028eabff2a49c4f6f7cc914d5af, the reversed form of the spec value.
#
# NVMe LOG 0xC0 -- OCP SMART / Health Extended. Offsets are little-endian.
#   0x00 16B  physical media units written      (we read the low 8 bytes)
#   0x10 16B  physical media units read         (low 8 bytes)
#   0x20  6B  bad user nand blocks, raw         <-- the counter that finds them
#   0x26  2B  bad user nand blocks, normalized
#   0x28  6B  bad system nand blocks, raw
#   0x2E  2B  bad system nand blocks, normalized
#   0x30  8B  xor recovery count                <-- separates straining from stable
#   0x38  8B  uncorrectable read error count    <-- non-zero means real data loss
#   0x40  8B  soft ecc error count
#   0x48  4B  end-to-end correction, detected
#   0x4C  4B  end-to-end correction, corrected
#   0x50  1B  system data percent used
#   0x51  7B  refresh count -- Solidigm return ~5e10 here, far larger than a plausible
#             count of refresh operations. Emitted verbatim; treat as vendor-specific
#             until confirmed. Useful only as a delta, not as an absolute.
#   0x58  4B  user data erase count, max        } max/min together prove wear vs defect:
#   0x5C  4B  user data erase count, min        } both at fleet median => not wear
#   0x60  1B  thermal throttling status
#   0x61  1B  thermal throttling event count
#   0x62  2B  dssd spec version (unused)
#   0x68  8B  pcie correctable error count
#   0x70  4B  incomplete shutdowns
#   0x78  1B  percent free blocks
#   0x80  2B  capacitor health -- spec says percent, but Solidigm P5430 return 116 and
#             138, so it is NOT a percentage on this vendor. Emitted as _raw, not _pct.
#   0x1F0 16B GUID -- validated before anything above is trusted
#
# NVMe LOG 0xCA -- Intel/Solidigm additional SMART. Read via `nvme intel smart-log-add`,
# which works on these parts. Key/value rows, so parsed by name not offset:
#   program_fail_count, erase_fail_count, wear_leveling_count (normalized),
#   e2e_error_detect_count, crc_error_count, thermal_throttle_status,
#   retry_buff_overflow_count, pll_lock_loss_counter, nand_bytes_written,
#   host_bytes_written
# NOTE pll_lock_loss_counter reads 256 on every SBFPFABU153T -- a
# firmware constant on this model, not a signal. Collected anyway for other models.
#
# SAS via sg_logs (sg3_utils), pages:
#   0x02 write errors      -> total uncorrected errors
#   0x03 read errors       -> total uncorrected errors
#   0x05 verify errors     -> total uncorrected errors
#   0x06 non-medium error  -> error count
#   0x11 ssd endurance     -> percentage used endurance indicator
#   0x15 background scan   -> medium scans with errors
#   0x15,0x1 pending defects -> pending defect count  (SBC-4; SUBPAGE 1, not the same
#            page as the background scan results at subpage 0 above)
#   0x18 protocol-specific port (SAS), one set per attached port, label port=<relative
#        target port id>:
#          attached SAS address, attached phy identifier -> sas_port_info
#          negotiated logical link rate                  -> sas_phy_link_rate_gbps
#          invalid DWORD count                           -> sas_phy_invalid_dwords_total
#          running disparity error count                 -> sas_phy_running_disparity_errors_total
#          loss of DWORD synchronization count           -> sas_phy_dword_sync_losses_total
#          phy reset problem count                       -> sas_phy_reset_problems_total
#        Counted by the DRIVE's receiver: the path from the expander or HBA phy through
#        the backplane to the drive. Cables upstream of an expander do not show here.
#        They run from the drive's last power-on or reset; a firmware flash zeroes them.
#        sas_port_info's attached address and phy tie a drive to a backplane position.
#        The four _total series are TYPE counter; read_sas_log_pages declares the HELP
#        and TYPE of all six with declare_metric.
#        The counters saturate rather than wrap. ST16000NM002G appears to stop at 255
#        (many read exactly 255, none more), while other models reach thousands. A
#        saturated counter reads flat, so increase() and rate() return 0 on exactly the
#        worst drives: alert on the value as well, not on rate alone.
#        sg3_utils 1.37 (EL7) prints "attached device type", "Loss of DWORD
#        synchronization =" and "Phy reset problem ="; 1.44 and later add "SAS" and "count".
#   0x2F informational exceptions -> ASC/ASCQ
#
# NOT COLLECTED, and why: endurance group log 0x09 and persistent event log 0x0D both
# read as unsupported through nvme-cli 1.16 (what EL8 ships) even though lpa=0x3e
# advertises the latter. That is a tooling limit, not a drive limit -- do not infer drive
# capability from it, and do not add a probe that will just log an error.
# =====================================================================================

# Absolute paths, deliberately. `command -v nvme` returns FALSE on EL7 hosts because
# /usr/sbin is not in a non-root user's PATH, even where nvme-cli is installed there, so
# a PATH-based check would silently skip the whole NVMe block on EL7. Both tools are
# optional: absent means the block is skipped, never an error.
NVMECLI=""
for c in /usr/sbin/nvme /usr/bin/nvme /sbin/nvme /bin/nvme; do
  [ -x "$c" ] && { NVMECLI="$c"; break; }
done
SGLOGS=""
for c in /usr/bin/sg_logs /usr/sbin/sg_logs /bin/sg_logs; do
  [ -x "$c" ] && { SGLOGS="$c"; break; }
done

# Assemble a little-endian unsigned integer of n bytes at offset o from a decimal byte
# stream held in awk array b[] (1-indexed). Kept in awk to avoid adding a python
# dependency to the collector. awk uses doubles, so values are exact to 2^53 (~9.0e15);
# every counter here stays well inside that, which is why the 16-byte media-unit fields
# are read as their low 8 bytes rather than in full.
read_nvme_log_pages() {
  local disk="$1" disk_type="$2" serial_number="$3" ocp_flag="$4"
  local labels="disk=\"${disk}\",type=\"${disk_type}\",serial_number=\"${serial_number}\""

  [ -z "${NVMECLI}" ] && return 0
  [ "${ocp_flag}" != "1" ] && return 0

  # --- OCP 0xC0, GUID-gated ---
  local raw
  raw="$("${NVMECLI}" get-log "${disk}" -i 0xc0 -l 512 -b 2>/dev/null | od -An -v -tu1 2>/dev/null)"
  if [ -n "${raw}" ]; then
    printf '%s\n' "${raw}" | awk -v labels="${labels}" '
      { for (i=1; i<=NF; i++) b[++n] = $i }
      function le(o, len,   s, k) { s=0; for (k=len-1; k>=0; k--) s = s*256 + b[o+k+1]; return s }
      function hx(o, len,   s, k) { s=""; for (k=0; k<len; k++) s = s sprintf("%02x", b[o+k+1]); return s }
      END {
        if (n < 512) exit                       # short buffer -> not a valid page
        g = hx(496, 16)
        if (g != "afd514c97c6f4f9ca4f2bfea2810afc5" && g != "c5af1028eabff2a49c4f6f7cc914d5af") exit
        p = "nvme_ocp_"
        printf "%sphysical_media_units_written_bytes{%s} %.0f\n", p, labels, le(0,8)
        printf "%sphysical_media_units_read_bytes{%s} %.0f\n",    p, labels, le(16,8)
        printf "%sbad_user_nand_blocks_raw{%s} %.0f\n",           p, labels, le(32,6)
        printf "%sbad_user_nand_blocks_normalized{%s} %.0f\n",     p, labels, le(38,2)
        printf "%sbad_system_nand_blocks_raw{%s} %.0f\n",          p, labels, le(40,6)
        printf "%sbad_system_nand_blocks_normalized{%s} %.0f\n",   p, labels, le(46,2)
        printf "%sxor_recovery_count{%s} %.0f\n",                  p, labels, le(48,8)
        printf "%suncorrectable_read_error_count{%s} %.0f\n",      p, labels, le(56,8)
        printf "%ssoft_ecc_error_count{%s} %.0f\n",                p, labels, le(64,8)
        printf "%se2e_detected_errors{%s} %.0f\n",                 p, labels, le(72,4)
        printf "%se2e_corrected_errors{%s} %.0f\n",                p, labels, le(76,4)
        printf "%ssystem_data_pct_used{%s} %.0f\n",                p, labels, le(80,1)
        printf "%srefresh_count{%s} %.0f\n",                       p, labels, le(81,7)
        printf "%suser_data_erase_count_max{%s} %.0f\n",           p, labels, le(88,4)
        printf "%suser_data_erase_count_min{%s} %.0f\n",           p, labels, le(92,4)
        printf "%sthermal_throttle_event_count{%s} %.0f\n",        p, labels, le(97,1)
        printf "%spcie_correctable_error_count{%s} %.0f\n",        p, labels, le(104,8)
        printf "%sincomplete_shutdowns{%s} %.0f\n",                p, labels, le(112,4)
        printf "%scapacitor_health_raw{%s} %.0f\n",                p, labels, le(128,2)
      }'
  fi

  # --- Intel/Solidigm 0xCA, key/value via the intel plugin ---
  # No GUID to check here; the plugin either understands the page or prints nothing. The
  # ocp= gate above is what keeps us from probing models that would just log an error.
  "${NVMECLI}" intel smart-log-add "${disk}" 2>/dev/null | awk -v labels="${labels}" '
    $2 == "program_fail_count"        { printf "nvme_vs_program_fail_count{%s} %s\n",        labels, $NF }
    $2 == "erase_fail_count"          { printf "nvme_vs_erase_fail_count{%s} %s\n",          labels, $NF }
    $2 == "wear_leveling_count"       { printf "nvme_vs_wear_leveling_normalized{%s} %s\n",  labels, $(NF-1) }
    $2 == "e2e_error_detect_count"    { printf "nvme_vs_e2e_error_detect_count{%s} %s\n",    labels, $NF }
    $2 == "crc_error_count"           { printf "nvme_vs_crc_error_count{%s} %s\n",           labels, $NF }
    $2 == "thermal_throttle_status"   { printf "nvme_vs_thermal_throttle_status{%s} %s\n",   labels, $NF }
    $2 == "retry_buff_overflow_count" { printf "nvme_vs_retry_buffer_overflow_count{%s} %s\n", labels, $NF }
    $2 == "pll_lock_loss_counter"     { printf "nvme_vs_pll_lock_loss_count{%s} %s\n",       labels, $NF }
    $2 == "nand_bytes_written"        { printf "nvme_vs_nand_bytes_written{%s} %s\n",         labels, $NF }
    $2 == "host_bytes_written"        { printf "nvme_vs_host_bytes_written{%s} %s\n",         labels, $NF }'
  return 0
}

# SAS counters that `smartctl -A` does not surface. sg3_utils is optional: on a host
# without sg_logs this is a no-op.
read_sas_log_pages() {
  local disk="$1" disk_type="$2" serial_number="$3"
  local labels="disk=\"${disk}\",type=\"${disk_type}\",serial_number=\"${serial_number}\""

  [ -z "${SGLOGS}" ] && return 0

  # Value extraction takes the FIRST INTEGER after the ':' or '=' delimiter, never a
  # field position. sg_logs appends qualifiers to some rows, e.g.
  #   "Number of background medium scans performed: 0 [not reported]"
  # where $NF is the string "reported]". Emitting that as a metric value produces a
  # non-numeric sample that Prometheus rejects, and nothing else would flag it.
  local vawk='
    function val(line,   s) {
      s = line
      sub(/^[^:=]*[:=][[:space:]]*/, "", s)
      if (match(s, /^-?[0-9]+/)) return substr(s, RSTART, RLENGTH)
      return ""
    }'

  local pg name
  for pg in 02:write 03:read 05:verify; do
    name="${pg#*:}"
    "${SGLOGS}" -p "0x${pg%%:*}" "${disk}" 2>/dev/null \
      | awk -v labels="${labels}" -v n="${name}" "${vawk}"'
          /Total uncorrected errors/ { v=val($0); if (v!="") printf "scsi_%s_uncorrected_errors{%s} %s\n", n, labels, v }'
  done

  "${SGLOGS}" -p 0x06 "${disk}" 2>/dev/null \
    | awk -v labels="${labels}" "${vawk}"'
        /Non-medium error count/ { v=val($0); if (v!="") printf "scsi_nonmedium_error_count{%s} %s\n", labels, v }'

  # SSD endurance page. HDDs do not implement 0x11 at all, so this correctly emits nothing
  # on spinners rather than a zero that would look like a healthy SSD. The figure is
  # exported as percentage_used, the name NVMe and SATA drives report wear under.
  "${SGLOGS}" -p 0x11 "${disk}" 2>/dev/null \
    | awk -v labels="${labels}" "${vawk}"'
        /[Pp]ercentage used endurance indicator/ { v=val($0); if (v!="") printf "percentage_used{%s} %s\n", labels, v }'

  "${SGLOGS}" -p 0x15 "${disk}" 2>/dev/null \
    | awk -v labels="${labels}" "${vawk}"'
        /Number of background scans performed/        { v=val($0); if (v!="") printf "scsi_background_scans_performed{%s} %s\n", labels, v }
        /Number of background medium scans performed/ { v=val($0); if (v!="") printf "scsi_background_medium_scans{%s} %s\n", labels, v }'

  # Pending Defects (SBC-4) lives at 0x15 SUBPAGE 1 -- a different page from the background
  # scan results at subpage 0 immediately above, despite sharing the page number. This is the
  # SAS counterpart to the ATA Current_Pending_Sector attribute, which reads 0 on every SAS
  # device because it only exists on ATA. So a drive can carry pending defects with ZERO grown
  # defects and be invisible to a grown-defect sweep entirely, e.g. 176 pending and 0
  # grown. Emit 0 when supported, nothing when not.
  #
  # Two spellings are matched so that a change of wording in sg3_utils doesn't silently
  # drop the metric: 1.44 (EL8) and 1.47 (EL9) both print "Pending defect count:", and
  # the SBC-4 label is the kind of text that gets tidied upstream.
  # val() is what keeps the looser pattern safe. The second alternative is unanchored, so
  # it would also match a hypothetical "Total Pending defects: N" line, but val() takes
  # the first integer after ':' or '=' and returns empty when there is none, and the
  # if (v!="") guard then emits nothing. So a false match can cost a missing sample,
  # never a wrong one. The page header, "Pending defects page [0x15,0x1]", matches
  # neither alternative: there is no colon after "defects".
  "${SGLOGS}" -p 0x15,0x1 "${disk}" 2>/dev/null \
    | awk -v labels="${labels}" "${vawk}"'
        /Pending defect count|Pending defects:/ { v=val($0); if (v!="") printf "scsi_pending_defect_count{%s} %s\n", labels, v }'

  # Informational exceptions carry the ASC/ASCQ the drive is asserting; 0 means none.
  # The hex->decimal conversion is done in the shell, not awk: strtonum() is a gawk
  # extension and this collector must not depend on which awk is installed.
  local asc asc_dec
  asc="$("${SGLOGS}" -p 0x2f "${disk}" 2>/dev/null \
        | awk '/[Aa]dditional sense code/ { gsub(/[^0-9A-Fa-fx]/,"",$NF); print $NF; exit }')"
  if [ -n "${asc}" ]; then
    asc_dec="$(printf '%d' "${asc}" 2>/dev/null)"
    [ -n "${asc_dec}" ] && echo "scsi_informational_exceptions_asc{${labels}} ${asc_dec}"
  fi

  # Grown defect list length -- the classic reallocation signal on SAS.
  "${SGLOGS}" --list "${disk}" 2>/dev/null \
    | awk -v labels="${labels}" '/[Gg]rown defect/ { for (i=1;i<=NF;i++) if ($i ~ /^[0-9]+$/) v=$i } END { if (v != "") printf "scsi_grown_defects{%s} %s\n", labels, v }'

  # Protocol-specific port page 0x18; fields and metrics are in the page inventory above
  # read_nvme_log_pages. Port is the key, which assumes one phy per port. SAS HDDs never
  # run wide ports; a SAS SSD that does would report that port's phys under one key. A
  # port with nothing attached (the
  # second port of a single-path drive) emits nothing. The counters come from the "="
  # rows; the phy event descriptors below them reuse the same names with a ":".
  declare_metric sas_port_info gauge "SAS port of a drive and the expander or HBA address and phy it attaches to (log page 0x18); always 1."
  declare_metric sas_phy_link_rate_gbps gauge "Negotiated logical link rate of a drive's SAS port in Gbit/s (log page 0x18)."
  declare_metric sas_phy_invalid_dwords_total counter "Invalid dwords received by a drive's SAS phy since its last power-on or reset; saturates rather than wraps (log page 0x18)."
  declare_metric sas_phy_running_disparity_errors_total counter "Running disparity errors received by a drive's SAS phy since its last power-on or reset; saturates rather than wraps (log page 0x18)."
  declare_metric sas_phy_dword_sync_losses_total counter "Losses of dword synchronization on a drive's SAS phy since its last power-on or reset; saturates rather than wraps (log page 0x18)."
  declare_metric sas_phy_reset_problems_total counter "Phy reset sequences that failed on a drive's SAS phy since its last power-on or reset; saturates rather than wraps (log page 0x18)."
  "${SGLOGS}" -p 0x18 "${disk}" 2>/dev/null \
    | awk -v labels="${labels}" "${vawk}"'
        function emit(   l) {
          if (port == "" || !attached) return
          l = labels ",port=\"" port "\""
          printf "sas_port_info{%s,attached_sas_address=\"%s\",attached_phy=\"%s\"} 1\n", l, addr, aphy
          if (rate != "") printf "sas_phy_link_rate_gbps{%s} %s\n", l, rate
          if (inv  != "") printf "sas_phy_invalid_dwords_total{%s} %s\n", l, inv
          if (disp != "") printf "sas_phy_running_disparity_errors_total{%s} %s\n", l, disp
          if (loss != "") printf "sas_phy_dword_sync_losses_total{%s} %s\n", l, loss
          if (rst  != "") printf "sas_phy_reset_problems_total{%s} %s\n", l, rst
        }
        /relative target port id =/ { emit(); port = val($0); attached = 1; addr = aphy = rate = inv = disp = loss = rst = "" }
        /attached (SAS )?device type: no device attached/ { attached = 0 }
        /^ *attached SAS address =/ { if ($NF ~ /^0x[0-9a-fA-F]+$/) addr = $NF }
        /^ *attached phy identifier =/ { aphy = val($0) }
        /negotiated logical link rate:/ { if (match($0, /[0-9.]+ Gbps/)) rate = substr($0, RSTART, RLENGTH - 5) }
        /^ *Invalid DWORD count =/ { inv = val($0) }
        /^ *Running disparity error count =/ { disp = val($0) }
        /^ *Loss of DWORD synchronization( count)? =/ { loss = val($0) }
        /^ *Phy reset problem( count)? =/ { rst = val($0) }
        END { emit() }'
  return 0
}


# ---------------------------------------------------------------------------
# PCIe link state
#
# A drive can silently run at a fraction of its bandwidth: an NVMe drive can sit at
# x1 of x4 on a live OSD with no alert of any kind. Export the negotiated link
# alongside BOTH caps so an alert can compare against what this drive in this
# slot can actually achieve.
#
# Read from the CONTROLLER, not the namespace. Under nvme_core.multipath=Y a
# namespace's ->device is a virtual nvme-subsystem with no PCI attributes, so
# /sys/block/<ns>/device/device dead-ends and every value comes back empty.
# /sys/class/nvme/<ctl>/device is the PCI device in both modes.
#
# The SLOT cap is what makes this alertable without a boot-drive exclusion:
# an M.2 boot pair negotiates 8.0 GT/s x2 and its upstream port advertises
# exactly 8.0 GT/s x2, so expected == negotiated and it never fires. Comparing
# against the DRIVE cap alone fires on every such boot device, and on every
# gen4 drive in a gen3 chassis.
emit_pcie_link_metrics() {
  local disk="$1" disk_type="$2" ctl pci up
  local cur_s cap_s slot_s cur_w cap_w slot_w exp_s exp_w
  # Empty in production. The self-test points this at a synthetic tree so the
  # expected = min(drive,slot) arithmetic can be driven with known values, which
  # grepping the source cannot verify.
  local sysfs="${VSMARTMON_SYSFS_ROOT:-}"

  # /dev/nvme0n1 -> nvme0 ; /dev/nvme0 -> nvme0
  ctl=$(basename "${disk}" | sed -E 's/n[0-9]+$//')
  [ -d "${sysfs}/sys/class/nvme/${ctl}" ] || return 0

  pci=$(readlink -f "${sysfs}/sys/class/nvme/${ctl}/device" 2>/dev/null) || return 0
  [ -r "${pci}/current_link_speed" ] || return 0
  up=$(dirname "${pci}")

  cur_s=$(awk '{print $1}' "${pci}/current_link_speed" 2>/dev/null)
  cap_s=$(awk '{print $1}' "${pci}/max_link_speed" 2>/dev/null)
  slot_s=$(awk '{print $1}' "${up}/max_link_speed" 2>/dev/null)
  cur_w=$(cat "${pci}/current_link_width" 2>/dev/null)
  cap_w=$(cat "${pci}/max_link_width" 2>/dev/null)
  slot_w=$(cat "${up}/max_link_width" 2>/dev/null)

  # every value must be numeric or we emit nothing: a partial read here would
  # look like a degraded link and page someone
  local v
  for v in "${cur_s}" "${cap_s}" "${slot_s}" "${cur_w}" "${cap_w}" "${slot_w}"; do
    [[ "${v}" =~ ^[0-9]+(\.[0-9]+)?$ ]] || return 0
  done

  # An UNTRAINED link is deliberately out of scope, and silence here is a
  # decision rather than a side effect. A link at zero width means the drive is
  # entirely offline, which surfaces as a down OSD -- a louder and more accurate
  # signal than a link-quality alert, and one that already has an owner.
  #
  # Being explicit matters because the kernel has three ways of saying "down"
  # and the numeric guard above only silences two of them. current_link_speed
  # reads "Unknown" when the speed code is unrecognized, but an untrained link
  # commonly leaves it at a perfectly numeric 2.5 GT/s -- PCI_EXP_LNKSTA_CLS
  # reads 1 when nothing has been negotiated -- alongside a width of 0. That
  # combination passes the guard and would fire as "x0 of x4".
  #
  # Which is exactly the wrong moment to page: a drive pulled without a clean
  # BMC eject leaves the endpoint in sysfs with a dead link until pciehp tears
  # it down, so this would turn routine drive replacement into an alert. A clean
  # eject removes the controller outright and never reaches here at all.
  [ "${cur_w}" -gt 0 ] 2>/dev/null || return 0

  # expected = the lower of what the drive can do and what the slot can carry
  exp_s=$(awk -v a="${cap_s}" -v b="${slot_s}" 'BEGIN{print (a<b)?a:b}')
  exp_w=$(awk -v a="${cap_w}" -v b="${slot_w}" 'BEGIN{print (a<b)?a:b}')

  local l="disk=\"${disk}\",type=\"${disk_type}\""
  echo "device_pcie_link_speed_gts{${l}} ${cur_s}"
  echo "device_pcie_link_speed_cap_gts{${l}} ${cap_s}"
  echo "device_pcie_slot_speed_cap_gts{${l}} ${slot_s}"
  echo "device_pcie_link_speed_expected_gts{${l}} ${exp_s}"
  echo "device_pcie_link_width{${l}} ${cur_w}"
  echo "device_pcie_link_width_cap{${l}} ${cap_w}"
  echo "device_pcie_slot_width_cap{${l}} ${slot_w}"
  echo "device_pcie_link_width_expected{${l}} ${exp_w}"
}

# The serial number from `smartctl -i` output on stdin, for the attribute parsers: the
# whole value, uppercased, the same as parse_smartctl_info puts in device_info.
read_serial_number() {
  grep -m1 '^Serial [Nn]umber:' | cut -f2- -d: | sed 's/^ *//; s/ *$//' | tr a-z A-Z
}

parse_smartctl_info() {
  local -i smart_available=0 smart_enabled=0 smart_healthy=0
  local disk="$1" disk_type="$2"
  # ratedendurance: published rated write endurance in TB (decimal), from the VENDOR
  # DATASHEET. Deliberately NOT derived from dwpd * capacity * 5yr: some vendors publish
  # DWPD against a 3-year warranty rather than 5, so that arithmetic silently overstates
  # endurance by ~67% for those parts. A SKU with no verified published figure is left at
  # 0, and the endurance metric is then simply not emitted for it -- a missing metric
  # beats a wrong one we would alert on. An arm whose figure is not straight from a
  # datasheet says so in its own comment: OPERATOR-SUPPLIED (deliberately below the
  # vendor's published rating, e.g. SSDPEWKX153T8 and MTFDDAV960TCB), press-sourced, or
  # DERIVED. DERIVED is the exception to the rule above: computed from other published
  # figures (a DWPD, or another capacity's TBW), with the arm showing the arithmetic and
  # any warranty term it assumed. WHEN A DATASHEET QUOTES ENDURANCE PER WORKLOAD,
  # ALWAYS TAKE THE 100% RANDOM WRITE FIGURE. This is not merely the conservative choice,
  # it is the correct one for Ceph: an OSD always sees a 100% random small-block
  # workload because of the IO blender effect -- client sequential streams are scattered
  # across many PGs and objects on many OSDs, so no OSD ever sees the sequential pattern
  # the higher rating is measured against. QLC parts in particular are quoted far higher
  # for sequential, and using that number would make the alert permissive by several
  # multiples on exactly the drives most at risk. variant: security variant -- standard |
  # sie-ise | sed | fips. Vendors ship a DIFFERENT firmware image per variant, and it is
  # encoded in the part number, so it needs to be a queryable label. iu = indirection unit
  # in KiB (logical-to-physical mapping granularity). Empty means not published / not yet
  # determined, NOT 4K -- do not default it. It matters because coarse-IU QLC parts (P5316
  # at 64K, P5336 at 16K) need min_alloc_size matched at OSD creation, and it varies BY
  # CAPACITY within a family, not just by family. ocp: set to 1 ONLY on models where OCP
  # log page 0xC0 has been verified to answer with a valid GUID on real hardware. Default
  # 0 means "do not probe" -- probing an unsupported log page permanently increments
  # num_err_log_entries, so silence is the safe default and the list grows only by
  # verification, never by assumption.
  local model_family='' device_model='' serial_number='' fw_version='' vendor='' product='' revision='' lun_id='' capacity='' dwpd=0 rpm=0 ff="none" media='' pcie_gen='' ratedendurance=0 variant='' iu='' sku_unrecognized=0 ocp=0
  while read line; do
    info_type="$(echo "${line}" | cut -f1 -d: | tr ' ' '_')"
    info_value="$(echo "${line}" | cut -f2- -d: | sed 's/^ *//' | sed 's/"/\\"/')"
    case "${info_type}" in
      Model_Family) model_family="${info_value}" ;;
      Model_Number|Device_Model) device_model="${info_value}" ;;
      Serial_Number|Serial_number) serial_number="$(echo "${info_value}" | tr a-z A-Z)" ;;
      Firmware_Version|Revision) fw_version="${info_value}" ;;
      Vendor) vendor="${info_value}" ;;
      Product) product="${info_value}" ; if [[ -z "${device_model}" ]]; then device_model="${product}" ; product="" ; fi ;;
      Logical_Unit_id) lun_id="${info_value}" ;;
    esac


    # Behind MegaRAID, label the disk by its -d type, e.g. sat+megaraid,3
    if [[ "${disk}" == /dev/bus/* ]]; then
      disk=${disk_type}
    fi

    # only SAS has a LUN here
    [[ ! -z "${lun_id}" ]] && disk_type="sas"

    if [[ "${info_type}" == 'SMART_support_is' ]]; then
      case "${info_value:0:7}" in
      Enabled) smart_enabled=1 ;;
      Availab) smart_available=1 ;;
      Unavail) smart_available=0 ;;
      esac
    fi
    if [[ "${info_type}" == 'SMART_overall-health_self-assessment_test_result' ]]; then
      case "${info_value:0:6}" in
      PASSED) smart_healthy=1 ;;
      esac
    elif [[ "${info_type}" == 'SMART_Health_Status' ]]; then
      case "${info_value:0:2}" in
      OK) smart_healthy=1 ;;
      esac
    fi
  done

  # ---------------------------------------------------------------------------------
  # Identity is now fully accumulated. Vendor inference and the SKU lookup run ONCE,
  # here, against the final identity, never once per line of `smartctl -i` output.
  # Inside the loop the lookup would go wrong three ways:
  #   1. a `*)` fall-through would reflect whether the case matched on the LAST line,
  #      not on any line;
  #   2. ${device_model} is empty on the early lines, so a fall-through would fire
  #      for every device;
  #   3. 28 arms rewrite ${device_model} to a value their own pattern no longer matches
  #      (e.g. pattern "Micron_9300_MTFDHAL7T6TDP" assigning "MTFDHAL7T6TDP", and every
  #      consumer 850/860 arm), so on the following line they would stop matching
  #      themselves and report as unrecognized.
  # ---------------------------------------------------------------------------------
  # Infer a vendor for drives that report none, so that a SKU missing from the table
  # below still gets a usable vendor label.

  if [[ "${vendor}" == "" ]]; then
    [[ "${device_model}" =~ ^[Dd][Ll]2400 ]]                 || [[ "${model_family}" =~ ^[Dd][Ll]2400 ]]                && vendor="Seagate"
    [[ "${device_model}" =~ [Tt][Oo][Ss][Hh][Ii][Bb][Aa] ]]  || [[ "${model_family}" =~ [Tt][Oo][Ss][Hh][Ii][Bb][Aa] ]] && vendor="Toshiba"
    [[ "${device_model}" =~ ^[Mm][Gg]0[345678] ]]            || [[ "${model_family}" =~ ^[Mm][Gg][0][345678] ]]         && vendor="Toshiba"
    [[ "${device_model}" =~ [Ii][Nn][Tt][Ee][Ll] ]]          || [[ "${model_family}" =~ [Ii][Nn][Tt][Ee][Ll] ]]         && vendor="Solidigm"
    # Solidigm-branded parts report "SOLIDIGM ...", not "INTEL ..." -- every drive sold
    # since the spinout. Without this line a NEW Solidigm model not yet in the SKU table
    # falls through with vendor="", which is precisely the case this block exists to cover.
    [[ "${device_model}" =~ [Ss][Oo][Ll][Ii][Dd][Ii][Gg][Mm] ]] || [[ "${model_family}" =~ [Ss][Oo][Ll][Ii][Dd][Ii][Gg][Mm] ]] && vendor="Solidigm"
    # Further vendors, so that a model missing from the SKU table still arrives with a
    # usable label rather than an empty one.
    # Match "hynix" alone, not "SK?hynix". No other vendor uses that string, so requiring
    # the SK prefix buys nothing and only adds ways to miss: drives brand themselves
    # "SKhynix", "SK hynix", "SK-hynix" and bare "HYNIX", and a ".?" separator also fails
    # on two spaces while wrongly matching any single character (SKQhynix). Label is
    # "Hynix" to match the existing SKU arm rather than introduce a second spelling.
    [[ "${device_model}" =~ [Hh][Yy][Nn][Ii][Xx] ]]             || [[ "${model_family}" =~ [Hh][Yy][Nn][Ii][Xx] ]]             && vendor="Hynix"
    [[ "${device_model}" =~ [Pp][Hh][Ii][Ss][Oo][Nn] ]]         || [[ "${model_family}" =~ [Pp][Hh][Ii][Ss][Oo][Nn] ]]         && vendor="Phison"
    [[ "${device_model}" =~ [Kk][Ii][Oo][Xx][Ii][Aa] ]]      || [[ "${model_family}" =~ [Kk][Ii][Oo][Xx][Ii][Aa] ]]     && vendor="Kioxia"
    [[ "${device_model}" =~ [Ww][Ee][Ss][Tt][Ee][Rn] ]]      || [[ "${model_family}" =~ [Ww][Ee][Ss][Tt][Ee][Rn] ]]     && vendor="WD"
    [[ "${device_model}" =~ [Ww][Dd][Cc] ]]                  || [[ "${model_family}" =~ [Ww][Dd][Cc] ]]                 && vendor="WD"
    [[ "${device_model}" =~ ^[Ww][Dd]100 ]]                  || [[ "${model_family}" =~ ^[Ww][Dd]100 ]]                 && vendor="WD"
    [[ "${device_model}" =~ [Ss][Ee][Aa][Gg][Aa][Tt][Ee] ]]  || [[ "${model_family}" =~ [Ss][Ee][Aa][Gg][Aa][Tt][Ee] ]] && vendor="Seagate"
    [[ "${device_model}" =~ ^[Ss][Tt][12][0123456789] ]]     || [[ "${model_family}" =~ ^[Ss][Tt][12][0123456789] ]]    && vendor="Seagate"
    [[ "${device_model}" =~ [Hh][Gg][Ss][Tt] ]]              || [[ "${model_family}" =~ [Hh][Gg][Ss][Tt] ]]             && vendor="HGST"
    [[ "${device_model}" =~ ^[Hh][Uu][HhSs] ]]               || [[ "${model_family}" =~ ^[Hh][Uu][HhSs] ]]              && vendor="HGST"
    [[ "${device_model}" =~ [Mm][Ii][Cc][Rr][Oo][Nn] ]]      || [[ "${model_family}" =~ [Mm][Ii][Cc][Rr][Oo][Nn] ]]     && vendor="Micron"
    [[ "${device_model}" =~ [Mm][Tt][Ff][Dd] ]]              || [[ "${model_family}" =~ [Mm][Tt][Ff][Dd] ]]             && vendor="Micron"
    [[ "${device_model}" =~ [Ss][Aa][Nn][Dd][Ii][Ss][Kk] ]]  || [[ "${model_family}" =~ [Ss][Aa][Nn][Dd][Ii][Ss][Kk] ]]  && vendor="SanDisk"
    [[ "${device_model}" =~ [Ss][Aa][Mm][Ss][Uu][Nn][Gg] ]]  || [[ "${model_family}" =~ [Ss][Aa][Mm][Ss][Uu][Nn][Gg] ]] && vendor="Samsung"
    [[ "${device_model}" =~ ^[Mm][Zz]7 ]]                    || [[ "${model_family}" =~ ^[Mm][Zz]7 ]]                   && vendor="Samsung"
  fi

  # Canonicalize whatever vendor we ended up with, whether it came from the SCSI
  # "Vendor:" field or from the inference above. smartctl reports the SCSI field in
  # UPPERCASE, so a SAS drive matching no SKU arm would keep that spelling and split
  # the label: vendor="SEAGATE" on one model and "Seagate" on the rest, and a query on
  # either spelling silently misses the other set. Runs regardless of whether vendor
  # was already set, which the inference block above cannot do.
  # Compare on a key with case, spaces, hyphens and underscores removed, rather than
  # enumerating spellings. Vendors present themselves inconsistently across the SCSI
  # Vendor: field, ATA model strings and smartctl's drivedb -- "Western Digital",
  # "WesternDigital", "WDC" and "WD" are all the same company, and "SK hynix" appears
  # with and without the space. Matching a separator-free key catches all of them and
  # any new spacing a vendor invents.
  _vkey="$(echo "${vendor}" | tr 'A-Z' 'a-z' | tr -d ' _-')"
  case "${_vkey}" in
    seagate)                    vendor="Seagate" ;;
    toshiba)                    vendor="Toshiba" ;;
    kioxia)                     vendor="Kioxia" ;;
    micron)                     vendor="Micron" ;;
    samsung)                    vendor="Samsung" ;;
    solidigm|intel)             vendor="Solidigm" ;;
    hgst|hitachi|hitachigst)    vendor="HGST" ;;
    sandisk)                    vendor="SanDisk" ;;
    kingston)                   vendor="Kingston" ;;
    hynix|skhynix)              vendor="Hynix" ;;
    wd|wdc|westerndigital)      vendor="WD" ;;
  esac
  unset _vkey

  # The SKU table: one arm per part number, giving one canonical vendor, product,
  # capacity in GB, form factor, interface, and endurance for each. smartctl and
  # drivedb.h name the same drive differently across vendors, models, and firmware, so
  # the table is what lets a single query match every drive of a kind. First match wins.
  # HDD lineage for vendor labels: IBM -> Hitachi (HGST) -> WD.
  #
  # Fields an arm sets. Unset fields keep the defaults on the local line at the top of
  # parse_smartctl_info, whose notes cover ratedendurance, variant, iu, and ocp in full.
  #   device_model    canonical part number, replacing what smartctl reported
  #   product         product line, e.g. PM983 or 5210ION
  #   capacity        GB, decimal
  #   vendor          canonical vendor spelling
  #   media           ssd or hdd; every arm sets it (self-test check 14)
  #   ff              form factor: sff, lff, m.2, u.2, u.3, e1.s, e1.l, e3.s, e3.l, nf1
  #   interface       sata, sas, or nvme
  #   pcie_gen        PCIe generation, NVMe only
  #   dwpd            drive writes per day, on a 5-year basis
  #   ratedendurance  TB written, from the datasheet's 100% random-write figure
  #   variant         security or hardware variant from the part number, e.g. SED, FIPS
  #   iu              indirection unit in KiB, only where the vendor publishes it
  #   ocp             1 only where OCP log page 0xC0 is verified on real hardware
  #   rpm             HDD spindle speed

  case $device_model in
      *"SSDSC2BX200G4R")
          device_model="SSDSC2BX200G4R"     ; product="S3610"
          capacity=200                      ; vendor="Solidigm"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=3.0 ;;
      *"SSDSC2KG480G8R")
                                              product="S4610"
          capacity=480                      ; vendor="Solidigm"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=3.0 ;;
      *"SSDSC2KG240G8R")
                                              product="S4610"
          capacity=240                      ; vendor="Solidigm"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=3.0 ;;
      *"SSDSC2BB240G4")
          device_model="SSDSC2BB240G4"      ; product="S3500"
          capacity=240                      ; vendor="Solidigm"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.3 ;;
      *"SSDSC2BB800G7")
          device_model="SSDSC2BB800G7"      ; product="S3520"
          capacity=800                      ; vendor="Solidigm"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1.0 ;;
      "Dell Express Flash NVMe P4610 1.6TB SFF")
          device_model="P4610"              ; product="P4610-Dell"
          capacity=1600                     ; vendor="Solidigm"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=3.0 ;;
      "Dell Express Flash NVMe P4610 3.2TB SFF")
          device_model="P4610"              ; product="P4610-Dell"
          capacity=3200                     ; vendor="Solidigm"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=3.0 ;;
      "Dell Express Flash NVMe P4600 3.2TB SFF")
          device_model="P4600"              ; product="P4600-Dell"
          capacity=3200                     ; vendor="Solidigm"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=3.0 ;;
      "Dell Express Flash NVMe P4500 2.0TB*")
          device_model="P4500"              ; product="P4500-Dell"
          capacity=2000                     ; vendor="Solidigm"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=1.0 ;;
      "Dell Ent NVMe P5600 MU U.2 3.2TB")
          device_model="P5600"              ; product="P5600-Dell"
          capacity=3200                     ; vendor="Solidigm"
          media="ssd"                       ; ff="u.2"
          interface="nvme"
          dwpd=3.0 ;;
      "Dell Ent NVMe P5600 MU U.2 1.6TB")
          device_model="P5600"              ; product="P5600-Dell"
          capacity=1600                     ; vendor="Solidigm"
          media="ssd"                       ; ff="u.2"
          interface="sata"
          dwpd=3.0 ;;
      # D3-S4510, not S4500. The G8 suffix is the 2018 generation (the S4500 960GB is
      # SSDSC2KB960G7), the D3-S4510/S4610 brief lists a 960GB 2.5in SKU, and the drives
      # report firmware XCV10132 -- Intel's SATA prefixes split SCV* = S4500/S4600 from
      # XCV* = S4510/S4610. smartctl cannot settle it: drivedb reports the family as
      # "Intel S4510/S4610/S4500/S4600 Series SSDs", lumping all four together.
      # dwpd dropped rather than corrected -- 1.1 was the S4500 figure, and the S4510
      # brief publishes only a family-level "up to 2 DWPD" with no per-capacity table.
      *"SSDSC2KB960G8")
          device_model="SSDSC2KB960G8"      ; product="S4510"
          capacity=960                      ; vendor="Solidigm"
          media="ssd"                       ; ff="sff"
          interface="sata" ;;
      *"SSDSC2BB800G4")
          device_model="SSDSC2BB800G4"      ; product="S3500"
          capacity=800                      ; vendor="Solidigm"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.3 ;;
      *"SSDPE2KE016T8")
          device_model="SSDPE2KE016T8"      ; product="P4610-Generic"
          capacity=1600                     ; vendor="Solidigm"
          media="ssd"                       ; ff="u.2"
          interface="sata"
          dwpd=3.0 ;;
      *"SSDSC2KG019T8")
          device_model="SSDSC2KG019T8"      ; product="S4610-Generic"
          capacity=1600                     ; vendor="Solidigm"
          media="ssd"                       ; ff="u.2"
          interface="sata"
          dwpd=3.0 ;;
      *"SSDSC2BX800G4")
          device_model="SSDSC2BX800G4"      ; product="S3610"
          capacity=800                      ; vendor="Solidigm"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=3.0 ;;
      *"SSDSC2BB160G4")
          device_model="SSDSC2BB160G4"      ; product="S3500"
          capacity=160                      ; vendor="Solidigm"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.3 ;;
      *"SSDSC2BB240G6")
          device_model="SSDSC2BB240G6"      ; product="S3510"
          capacity=240                      ; vendor="Solidigm"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.3 ;;
      *"SSDSC2BB120G7R")
                                              product="S3520"
          capacity=120                      ; vendor="Solidigm"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1.0 ;;
      *"SSDSC2KG240G7R")
                                              product="S4600"
          capacity=240                      ; vendor="Solidigm"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1.0 ;;
      *"SSDSC2KG480GZR")
                                              product="S4620"
          capacity=480                      ; vendor="Solidigm"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=3.0 ;;
      *"SSDSC2KB240G8R")
                                              product="S4510"
          capacity=240                      ; vendor="Solidigm"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=2.0 ;;
      *"SSDSC2KB480G8R")
                                              product="S4510"
          capacity=480                      ; vendor="Solidigm"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1.3 ;;
      *"SSDSA2CW120G3"*)
          device_model="SSDSA2CW120G3"      ; product="320"
          capacity=120                      ; vendor="Solidigm"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1.0 ;;
      *"SSDSC2CW120A3"*)
          device_model="SSDSC2CW120A3"      ; product="520"
          capacity=120                      ; vendor="Solidigm"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=2.0 ;;
      *"SSDPE2KX020T7T"*)
          device_model="SSDPE2KX020T7T"     ; product="S4500"
          capacity=1920                     ; vendor="Solidigm"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1.0 ;;
      *"SSDSC2KG240G8*")
          device_model="SSDSC2KG240G8"      ; product="S4610"
          capacity=240                      ; vendor="Solidigm"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=3.0 ;;
      # 0.41 DWPD, not 0.34: the D5-P5316 product brief (346528-001) Endurance row reads
      # "0.41 DWPD (100% 64KB Random Write workload)" -- already the random basis, and it
      # is a single family figure covering both 15.36TB and 30.72TB.
      # ratedendurance is DERIVED, not published: the brief gives TBW only for the
      # 30.72TB part (22,930 TBW, footnote 5), so this is that figure scaled by capacity
      # at the same basis. Replace with a published per-capacity value if the full tech
      # prod spec ever turns up.
      # iu=64: the P5316 is a 64KB indirection unit part. This is the one that bites at
      # OSD creation -- min_alloc_size has to be matched to it, and auto-detect has been
      # unreliable on P5316 vs P5336 because their optimal_io_size differs.
      *"SSDPFWNV153TZ"*)
          device_model="SSDPFWNV153TZ"      ; product="P5316"
          capacity=15360                    ; vendor="Solidigm"
          media="ssd"                       ; ff="e1.l"
          interface="nvme"                  ; pcie_gen=4
          dwpd=0.41                         ; ratedendurance=11465
                                              iu=64
                                              ocp=1 ;;
      # ratedendurance 22700 is OPERATOR-SUPPLIED, not from a datasheet, and it does not
      # reconcile with the 1 DWPD claim: 15.36 TB x 1 DWPD x 365 x 5 = 28,032 TB, not
      # 22,700. So the two figures are on different bases (22.7 PBW is likely a JESD219
      # random-workload number while 1 DWPD is the nominal claim). Using the LOWER value
      # deliberately -- it is the conservative choice for wear alerting, firing earlier
      # rather than later. Replace if the E1.L spec ever becomes obtainable; the public
      # DC P4510 brief covers only U.2 1-8TB.
      *"SSDPEWKX153T8"*)
          device_model="SSDPEWKX153T8"      ; product="P4510"
          capacity=15360                    ; vendor="Solidigm"
          media="ssd"                       ; ff="e1.l"
          interface="nvme"                  ; pcie_gen=3
          dwpd=1.0                          ; ratedendurance=22700 ;;
      *"SSDPE2KX020T8"*)
          device_model="SSDPE2KX020T8"      ; product="P4510"
          capacity=1920                     ; vendor="Solidigm"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=1.0 ;;
      *"SSDPE2KX010T8"*)
          device_model="SSDPE2KX010T8"      ; product="P4510"
          capacity=960                      ; vendor="Solidigm"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=1.0 ;;
      *"SSDPF2KX076T1"*)
          device_model="SSDPF2KX076T1"      ; product="P5520"
          capacity=7680                     ; vendor="Solidigm"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1.0                          ; ratedendurance=14016

                                              ocp=1 ;;
      *"SSDPF2KX076TZ"*)
          device_model="SSDPF2KX076TZ"      ; product="P5510"
          capacity=7680                     ; vendor="Solidigm"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1.0                          ; ratedendurance=14016 ;;
      *"SBFPFABU153T"*)
          device_model="SBFPFABU153T"       ; product="P5430"
          capacity=15360                    ; vendor="Solidigm"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=4
          dwpd=0.58                         ; ratedendurance=16000

                                              ocp=1 ;;
      *"SBFPFABU307T"*)
          device_model="SBFPFABU307T"       ; product="P5430"
          capacity=30720                    ; vendor="Solidigm"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=4
          dwpd=0.58                         ; ratedendurance=32000

                                              ocp=1 ;;
      *"SBFPF2BU153T"*)
          device_model="SBFPF2BU153T"       ; product="P5430"
          capacity=15360                    ; vendor="Solidigm"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=0.58                         ; ratedendurance=16000

                                              ocp=1 ;;
      *"SBFPF2BU307T"*)
          device_model="SBFPF2BU307T"       ; product="P5430"
          capacity=30720                    ; vendor="Solidigm"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=0.58                         ; ratedendurance=32000

                                              ocp=1 ;;

      *"WD8004FRYZ-01VAEB0")
          device_model="WD8004FRYZ"         ; product="Gold"
          capacity=8000                     ; vendor="WD"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      "HUS722T2TALA600")
                                              product="Ultrastar7k2"
          capacity=2000                     ; vendor="WD"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      "HUS728T8TAL5200")
                                              product="UltrastarDC"
          capacity=8000                     ; vendor="WD"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"WD2005FBYZ-01YCBB2")
          device_model="WD2005FBYZ-01YCBB2" ; product="Gold"
          capacity=2000                     ; vendor="WD"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"HUS726040ALA614")
          device_model="HUS726040ALA614"    ; product="Ultrastar7K6000"
          capacity=4000                     ; vendor="WD"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"WD1004FBYZ")
                                              product="Re"
          capacity=1000                     ; vendor="WD"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"WD10JFCX-68N6GN0")
          device_model="WD10JFCX-68N6GN0"   ; product="RedPlus"
          capacity=1000                     ; vendor="WD"
          media="hdd"                       ; ff="sff"
          interface="sata"

          rpm=5400 ;;
      *"WD8002FRYZ-01FF2B0")
                                              product="Gold"
          capacity=8000                     ; vendor="WD"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"WD121KRYZ-01W0RB0")
          device_model="WD121KRYZ-01W0RB0"  ; product="Gold"
          capacity=12000                    ; vendor="WD"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"WD101KRYZ-01JPDB1")
                                              product="Gold"
          capacity=10000                    ; vendor="WD"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"WD8003FRYZ-01JPDB1")
                                              product="Gold"
          capacity=8000                     ; vendor="WD"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"WD102KRYZ-01A5AB0")
          device_model="WD102KRYZ-01A5AB0"  ; product="Gold"
          capacity=10000                    ; vendor="WD"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"WD40EFRX-68WT0N0")
          device_model="WD40EFRX-68WT0N0"   ; product="Red"
          capacity=4000                     ; vendor="WD"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=5400 ;;
      *"WD60EFRX-68L0BN1")
          device_model="WD60EFRX-68L0BN1"   ; product="RedPlus"
          capacity=6000                     ; vendor="WD"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=5400 ;;
      *"WD60EFRX-68MYMN1")
          device_model="WD60EFRX-68MYMN1"   ; product="RedPlus"
          capacity=6000                     ; vendor="WD"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=5400 ;;
      *"HUH721212AL5200"*)
          device_model="HUH721212AL5200"    ; product="UltraStarHC520"
          capacity=12000                    ; vendor="WD"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"HUS722T1TALA600")
                                              product="Ultrastar7k2"
          capacity=6000                     ; vendor="WD"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"HUH721010AL5200")
                                              product="UltrastarHe10"
          capacity=10000                    ; vendor="WD"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"HUS722T1TALA604")
          device_model="HUS722T1TALA604"    ; product="Ultrastar7K2"
          capacity=1000                     ; vendor="WD"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"HUS726060ALE610")
          device_model="HUS726060ALE610"    ; product="Ultrastar7k6"
          capacity=6000                     ; vendor="WD"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"HUS726T4TALA6L0")
          device_model="HUS726T4TALA6L0"    ; product="UltrastarHC310"
          capacity=4000                     ; vendor="WD"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"WD5000BHTZ-04JCPV1")
          device_model="WD5000BHTZ"         ; product="VelociRaptor"
          capacity=500                      ; vendor="WD"
          media="hdd"                       ; ff="sff"
          interface="sata"

          rpm=10000 ;;
      *"WD20EFRX-68EUZN0")
          device_model="WD20EFRX"           ; product="RedPlus"
          capacity=2000                     ; vendor="WD"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=5400 ;;
      *"WD5000BHTZ-04JCPV0")
          device_model="WD5000BHTZ"         ; product="VelociRaptor"
          capacity=500                      ; vendor="WD"
          media="hdd"                       ; ff="sff"
          interface="sata"

          rpm=10000 ;;
      *"ST12000NM0007"*)
          device_model="ST12000NM0007"      ; product="Exos12"
          capacity=12000                    ; vendor="Seagate"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"ST20000NM002D"*)
          device_model="ST20000NM002D"      ; product="ExosX20"
          capacity=20000                    ; vendor="Seagate"
          media="hdd"                       ; ff="lff"
          interface="sas"

          rpm=7200 ;;
      *"ST20000NM007D"*)
          device_model="ST20000NM007D"      ; product="ExosX20"
          capacity=20000                    ; vendor="Seagate"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"ST24000NM007H"*)
          device_model="ST24000NM007H"      ; product="ExosX24"
          capacity=24000                    ; vendor="Seagate"
          media="hdd"                       ; ff="lff"
          interface="sas"

          rpm=7200 ;;
      *"ST16000NM007H"*)
          device_model="ST16000NM007H"      ; product="ExosX24"
          capacity=16000                    ; vendor="Seagate"
          media="hdd"                       ; ff="lff"
          interface="sas"

          rpm=7200 ;;
      *"ST20000NM002H"*)
          device_model="ST20000NM002H"      ; product="ExosX24"
          capacity=20000                    ; vendor="Seagate"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"ST20000NM007H"*)
          device_model="ST20000NM007H"      ; product="ExosX24"
          capacity=20000                    ; vendor="Seagate"
          media="hdd"                       ; ff="lff"
          interface="sas"

          rpm=7200 ;;
      *"ST18000NM000J"*)
          device_model="ST18000NM000J"      ; product="ExosX18"
          capacity=18000                    ; vendor="Seagate"
          media="hdd"                       ; ff="lff"
          interface="sas"

          rpm=7200 ;;
      *"ST16000NM004J"*)
          device_model="ST16000NM004J"      ; product="ExosX18"
          capacity=16000                    ; vendor="Seagate"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"ST16000NM002G"*)
          device_model="ST16000NM002G"      ; product="ExosX16"
          capacity=16000                    ; vendor="Seagate"
          media="hdd"                       ; ff="lff"
          interface="sas"

          rpm=7200 ;;
      *"ST16000NM001G"*)
          device_model="ST16000NM001G"      ; product="ExosX16"
          capacity=16000                    ; vendor="Seagate"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"ST8000NM014A"*)
          device_model="ST8000NM014A"       ; product="Exos7E10"
          capacity=8000                     ; vendor="Seagate"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"ST1000NM0055-1V410C"*)
                                              product="Exos7E8"
          capacity=1000                     ; vendor="Seagate"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"ST300MP0026"*)
                                              product="EntPerf"
          capacity=300                      ; vendor="Seagate"
          media="hdd"                       ; ff="sff"
          interface="sata"

          rpm=15000 ;;
      *"ST2000NM0155"*)
                                              product="Exos7E8"
          capacity=2000                     ; vendor="Seagate"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"ST1000NM0033-9ZM173"*)
                                              product="ConstellationES.3"
          capacity=1000                     ; vendor="Seagate"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"ST2000NM012A-2MP130"*)
                                              product="Exos7E8"
          capacity=2000                     ; vendor="Seagate"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"ST10000NM0096"*)
                                              product="ExosX10"
          capacity=10000                    ; vendor="Seagate"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"ST1000NX0473"*)
                                              product="Exos7E2000"
          capacity=1000                     ; vendor="Seagate"
          media="hdd"                       ; ff="sff"
          interface="sata"

          rpm=7200 ;;
      *"ST1000NX0443"*)
                                              product="Exos7E2000"
          capacity=1000                     ; vendor="Seagate"
          media="hdd"                       ; ff="sff"
          interface="sata"

          rpm=7200 ;;
      *"ST2000NM013A"*)
                                              product="Exos7E8"
          capacity=2000                     ; vendor="Seagate"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"DL2400MM0159"*)
                                              product="Exos10E2400"
          capacity=2400                     ; vendor="Seagate"
          media="hdd"                       ; ff="sff"
          interface="sata"

          rpm=10000 ;;
      *"ST4000NM018B"*)
                                              product="Exos7E10"
          capacity=4000                     ; vendor="Seagate"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"MG03ACA100")
          device_model="MG03ACA100"         ; product="MG03"
          capacity=3000                     ; vendor="Toshiba"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"MG04ACA200NY")
          device_model="MG04ACA200NY"       ; product="MG04"
          capacity=2000                     ; vendor="Toshiba"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"MG04ACA400N")
          device_model="MG04ACA400N"        ; product="MG04"
          capacity=4000                     ; vendor="Toshiba"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"MG08ADA400NY")
          device_model="MG08ADA400NY"       ; product="MG08-D"
          capacity=4000                     ; vendor="Toshiba"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"MG06SCA800EY")
                                              product="MG06"
          capacity=8000                     ; vendor="Toshiba"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"MG04SCA20ENY")
                                              product="MG04"
          capacity=2000                     ; vendor="Toshiba"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      *"MG04ACA100NY")
          device_model="MG04ACA100NY"       ; product="MGA04"
          capacity=1000                     ; vendor="Toshiba"
          media="hdd"                       ; ff="lff"
          interface="sata"

          rpm=7200 ;;
      # dwpd is an estimate: Hynix publishes no specification for this part.
      "HFS480G32FEH*")
                                              product="HFS"
          capacity=480                      ; vendor="Hynix"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=3.0 ;;

      *"MZ7LH480HBHQ0D3"*)
                                              product="PM883a"
          capacity=480                      ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=3.6 ;;
      *"MZ7KH480HAHQ0D3"*)
                                              product="SM883"
          capacity=480                      ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=3.0 ;;
      # U.2, not M.2. The PM9A3 Data Sheet Rev 1.0 Form Factor row reads "2.5 inch U.2"
      # and lists MZQL2960HCJR-00W07 under it; the M.2 PM9A3 960GB is MZ1L2960HCJR.
      # The MZQL2 prefix is U.2 across the whole family.
      *"MZQL2960HCJR"*)
          device_model="MZQL2960HCJR"       ; product="PM9A3"
          capacity=960                      ; vendor="Samsung"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1.0                          ; ratedendurance=1752

                                              ocp=1 ;;
      *"MZQL21T9HCJR"*)
          device_model="MZQL21T9HCJR"       ; product="PM9A3"
          capacity=1920                     ; vendor="Samsung"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1.0                          ; ratedendurance=3504

                                              ocp=1 ;;
      *"MZQL23T8HCLS"*)
          device_model="MZQL23T8HCLS"       ; product="PM9A3"
          capacity=3840                     ; vendor="Samsung"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1.0                          ; ratedendurance=7008

                                              ocp=1 ;;
      *"MZQL27T6HBLA"*)
          device_model="MZQL27T6HBLA"       ; product="PM9A3"
          capacity=7680                     ; vendor="Samsung"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1.0                          ; ratedendurance=14016

          variant="standard"                ; ocp=1 ;;
      *"MZQL215THBLA"*)
          device_model="MZQL215THBLA"       ; product="PM9A3"
          capacity=15360                    ; vendor="Samsung"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1.0                          ; ratedendurance=28032

          variant="standard"                ; ocp=1 ;;
      *"MZ1L2960HCJR"*)
          device_model="MZ1L2960HCJR"       ; product="PM9A3"
          capacity=960                      ; vendor="Samsung"
          media="ssd"                       ; ff="m.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1.0                          ; ratedendurance=1752

                                              ocp=1 ;;
      *"MZ1L21T9HCLS"*)
          device_model="MZ1L21T9HCLS"       ; product="PM9A3"
          capacity=1920                     ; vendor="Samsung"
          media="ssd"                       ; ff="m.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1.0                          ; ratedendurance=3504

                                              ocp=1 ;;
      *"MZWLO7T6HBLA"*)
          device_model="MZWLO7T6HBLA"       ; product="PM1743"
          capacity=7680                     ; vendor="Samsung"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1.0

                                              ocp=1 ;;
      # BM1743 61.44 TB QLC (v7 QLC V-NAND), U.2. Note the prefix: MZWM = BM1743, MZWL =
      # PM1743/PM9D3a.
      # dwpd 0.26 and ratedendurance 29153 TB are from press/ServeTheHome coverage of the
      # launch, NOT a Samsung datasheet -- 0.26 * 61.44 TB * 1825 d = 29155, so the
      # figures are self-consistent on a 5-year basis, but CONFIRM AGAINST THE DATASHEET
      # before trusting the endurance metric on these. Also unconfirmed whether 29153 is
      # the random or sequential rating; for a QLC part that matters (see the note on
      # ratedendurance).
      *"MZWMO61THCLF"*)
          device_model="MZWMO61THCLF"       ; product="BM1743"
          capacity=61440                    ; vendor="Samsung"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=0.26                         ; ratedendurance=29153 ;;

      # Samsung quotes PM983 DWPD over a 3-year warranty term. dwpd here is restated
      # on the table's 5-year basis: ratedendurance / (capacity x 5 x 365).
      *"MZ1LB960")
          device_model="MZ1LB960"           ; product="PM983"
          capacity=960                      ; vendor="Samsung"
          media="ssd"                       ; ff="m.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=0.78                         ; ratedendurance=1366 ;;
      *"MZ1LB960HAJQ"*)
          device_model="MZ1LB960HAJQ"       ; product="PM983"
          capacity=960                      ; vendor="Samsung"
          media="ssd"                       ; ff="m.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=0.78                         ; ratedendurance=1366 ;;
      *"MZQLB960HAJR"*)
          device_model="MZQLB960HAJR"       ; product="PM983"
          capacity=960                      ; vendor="Samsung"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=0.78                         ; ratedendurance=1366 ;;
      *"MZQLB3T8HALS"*)
          device_model="MZQLB3T8HALS"       ; product="PM983"
          capacity=3840                     ; vendor="Samsung"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=0.78                         ; ratedendurance=5466 ;;

      *"MZQLB7T6HMLA"*)
          device_model="MZQLB7T6HMLA"       ; product="PM983"
          capacity=7680                     ; vendor="Samsung"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=0.78                         ; ratedendurance=10932 ;;
      *"MZ4LB7T6HMLA"*)
          device_model="MZ4LB7T6HMLA"       ; product="PM983"
          capacity=7680                     ; vendor="Samsung"
          media="ssd"                       ; ff="nf1"
          interface="nvme"                  ; pcie_gen=3
          dwpd=0.78                         ; ratedendurance=10932 ;;
      *"MZ4LB15THMLA"*)
          device_model="MZ4LB15THMLA"       ; product="PM983"
          capacity=15360                    ; vendor="Samsung"
          media="ssd"                       ; ff="nf1"
          interface="nvme"                  ; pcie_gen=3
          dwpd=0.78                         ; ratedendurance=21865 ;;

      # NF1, which Samsung also calls M.3.
      *"MZ4LB3T8HALS"*)
          device_model="MZ4LB3T8HALS"       ; product="PM983"
          capacity=3840                     ; vendor="Samsung"
          media="ssd"                       ; ff="nf1"
          interface="nvme"                  ; pcie_gen=3
          dwpd=0.78                         ; ratedendurance=5466 ;;


      *"MZ1LB1T9HALS"*)
          device_model="MZ1LB1T9HALS"       ; product="PM983"
          capacity=1920                     ; vendor="Samsung"
          media="ssd"                       ; ff="m.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=0.78                         ; ratedendurance=2733 ;;

      *"MZ7LH960"*)
          device_model="MZ7LH960"           ; product="PM883"
          capacity=960                      ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1.0 ;;
      *"MZ7L33T8"*)
          device_model="MZ7L33T800"         ; product="PM893"
          capacity=3840                     ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1.0 ;;
      *"MZ7LH7T6"*)
          device_model="MZ7LH7T6"           ; product="PM883"
          capacity=7680                     ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1.0 ;;
      *"MZ7LH1T9"*)
          device_model="MZ7LH1T9"           ; product="PM883"
          capacity=1920                     ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1.0 ;;

      *"MZ7L37T6"*)
          device_model="MZ7L37T6"           ; product="PM893"
          capacity=7680                     ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1.0 ;;

      *"MZWL6960HFJA"*)
          device_model="MZWL6960HFJA"       ; product="PM9D3a"
          capacity=960                      ; vendor="Samsung"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1.0

                                              ocp=1 ;;
      # PM9D3a.
      # MZWL6 = PM9D3a, MZWLO = PM1743. NOT BM1743, which is the high-capacity QLC
      # line. ratedendurance unset pending a PM9D3a datasheet.
      *"MZWL67T6HBLC"*)
          device_model="MZWL67T6HBLC"       ; product="PM9D3a"
          capacity=7680                     ; vendor="Samsung"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1.0

                                              ocp=1 ;;
      *"MZWL61T9HFLT"*)
          device_model="MZWL61T9HFLT"       ; product="PM9D3a"
          capacity=1920                     ; vendor="Samsung"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1.0

                                              ocp=1 ;;
      # Consumer 850, one arm per SKU. TBW is verbatim from the Samsung SSD Limited
      # Warranty (English US) per-capacity table, which is the only place Samsung
      # publishes it -- the 850 PRO product brief quotes a blanket "150TBW" for the whole
      # family and is wrong for 512GB and up:
      #     850 EVO  120/250GB 75    500GB/1TB 150   2TB/4TB 300      (5-year warranty)
      #     850 PRO  128/256GB 150   512GB/1TB 300   2TB 450  4TB 600 (10-year warranty)
      # Capacity follows this table's convention -- 15/16 of the power of two, so a "1TB"
      # drive is 960 -- NOT Samsung's decimal labelling. dwpd is DERIVED as
      # TBW/(capacity * warranty years), using each line's own warranty term, and is the
      # only figure here that is not vendor-quoted. EVO and PRO land on near-identical
      # dwpd because PRO doubles the TBW over double the term.
      #
      # Patterns are two globs so an M.2 or mSATA variant still matches: the string
      # "850 EVO M.2 1TB" has the form factor between family and capacity.
      # The generic "Samsung SSD 850" arm MUST stay last -- first match wins, and when it
      # preceded these it silently swallowed every PRO drive.
      *"850 EVO"*"120GB"*)
          device_model="850EVO"             ; product="850EVO"
          capacity=120                      ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.34                         ; ratedendurance=75 ;;
      *"850 EVO"*"250GB"*)
          device_model="850EVO"             ; product="850EVO"
          capacity=240                      ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.17                         ; ratedendurance=75 ;;
      *"850 EVO"*"500GB"*)
          device_model="850EVO"             ; product="850EVO"
          capacity=480                      ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.17                         ; ratedendurance=150 ;;
      *"850 EVO"*"1TB"*)
          device_model="850EVO"             ; product="850EVO"
          capacity=960                      ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.09                         ; ratedendurance=150 ;;
      *"850 EVO"*"2TB"*)
          device_model="850EVO"             ; product="850EVO"
          capacity=1920                     ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.09                         ; ratedendurance=300 ;;
      *"850 EVO"*"4TB"*)
          device_model="850EVO"             ; product="850EVO"
          capacity=3840                     ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.04                         ; ratedendurance=300 ;;
      *"850 PRO"*"128GB"*)
          device_model="850PRO"             ; product="850PRO"
          capacity=120                      ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.34                         ; ratedendurance=150 ;;
      *"850 PRO"*"256GB"*)
          device_model="850PRO"             ; product="850PRO"
          capacity=240                      ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.17                         ; ratedendurance=150 ;;
      *"850 PRO"*"512GB"*)
          device_model="850PRO"             ; product="850PRO"
          capacity=480                      ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.17                         ; ratedendurance=300 ;;
      *"850 PRO"*"1TB"*)
          device_model="850PRO"             ; product="850PRO"
          capacity=960                      ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.09                         ; ratedendurance=300 ;;
      *"850 PRO"*"2TB"*)
          device_model="850PRO"             ; product="850PRO"
          capacity=1920                     ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.06                         ; ratedendurance=450 ;;
      *"850 PRO"*"4TB"*)
          device_model="850PRO"             ; product="850PRO"
          capacity=3840                     ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.04                         ; ratedendurance=600 ;;
      # Fallback only: sysfs truncates the model to "Samsung SSD 850" while smartctl gives
      # the full string, so this catches a truncated read or an unlisted capacity.
      # Capacity is deliberately unset rather than guessed.
      *"Samsung SSD 850"*)
          device_model="Samsung SSD 850"    ; product="850"
                                              vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata" ;;

      # Consumer 860, one arm per SKU x form factor. TBW is verbatim from the Samsung SSD
      # Limited Warranty (English US) per-capacity table, the only place Samsung publishes
      # it -- the product brief does not break TBW out by capacity at all:
      #      860 EVO  250GB 150   500GB 300   1TB  600   2TB 1200   4TB 2400   (5-year)
      #      860 PRO  256GB 300   512GB 600   1TB 1200   2TB 2400   4TB 4800   (5-year)
      # NOTE the 860 PRO warranty is 5 years, NOT the 10 the 850 PRO carries. So unlike
      # the 850 pair -- where a doubled TBW over a doubled term lands PRO and EVO on the
      # same dwpd -- 860 PRO dwpd is genuinely DOUBLE the EVO's.
      # dwpd is DERIVED as TBW/(capacity * 5 * 365) and is the only figure here that is
      # not vendor-quoted. Every capacity lands on the same value: 0.34 EVO, 0.68 PRO.
      # Capacity follows this table's convention, 15/16 of the power of two, so a "1TB"
      # drive is 960. These consumer parts really report 1,000,204,886,016 bytes, so the
      # label understates by ~4%; kept for consistency with the rest of the table, and
      # dwpd is derived on the same 960 so the two stay reconciled.
      #
      # There is no 8TB 860 in either line and no 4TB M.2: the warranty table stops at 4TB
      # and 8TB SATA is 870 QVO, so neither has an arm. mSATA is not enumerated ("msata"
      # is not in this table's ff vocabulary); it falls to the generic arm.
      #
      # The generic "Samsung SSD 860" arm MUST stay LAST -- first match wins, and putting
      # it first is the mistake that silently swallowed every 850 PRO drive. It also
      # catches 860 QVO and 860 DCT, which have their own much lower endurance, so it
      # deliberately sets no capacity and no ratedendurance;
      # device_rated_endurance_missing then fires.
      *"860 EVO M.2 250GB"*|*"SSD_860_EVO_M.2_250GB"*)
          device_model="860EVO"             ; product="860EVO"
          capacity=240                      ; vendor="Samsung"
          media="ssd"                       ; ff="m.2"
          interface="sata"
          dwpd=0.34                         ; ratedendurance=150 ;;
      *"860 EVO M.2 500GB"*)
          device_model="860EVO"             ; product="860EVO"
          capacity=480                      ; vendor="Samsung"
          media="ssd"                       ; ff="m.2"
          interface="sata"
          dwpd=0.34                         ; ratedendurance=300 ;;
      *"860 EVO M.2 1TB"*)
          device_model="860EVO"             ; product="860EVO"
          capacity=960                      ; vendor="Samsung"
          media="ssd"                       ; ff="m.2"
          interface="sata"
          dwpd=0.34                         ; ratedendurance=600 ;;
      *"860 EVO M.2 2TB"*)
          device_model="860EVO"             ; product="860EVO"
          capacity=1920                     ; vendor="Samsung"
          media="ssd"                       ; ff="m.2"
          interface="sata"
          dwpd=0.34                         ; ratedendurance=1200 ;;

      *"860 EVO 250GB"*)
          device_model="860EVO"             ; product="860EVO"
          capacity=240                      ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.34                         ; ratedendurance=150 ;;
      *"860 EVO 500GB"*)
          device_model="860EVO"             ; product="860EVO"
          capacity=480                      ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.34                         ; ratedendurance=300 ;;
      *"860 EVO 1TB"*)
          device_model="860EVO"             ; product="860EVO"
          capacity=960                      ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.34                         ; ratedendurance=600 ;;
      *"860 EVO 2TB"*)
          device_model="860EVO"             ; product="860EVO"
          capacity=1920                     ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.34                         ; ratedendurance=1200 ;;
      *"860 EVO 4TB"*)
          device_model="860EVO"             ; product="860EVO"
          capacity=3840                     ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.34                         ; ratedendurance=2400 ;;

      *"860 PRO 256GB"*)
          device_model="860PRO"             ; product="860PRO"
          capacity=240                      ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.68                         ; ratedendurance=300 ;;
      *"860 PRO 512GB"*)
          device_model="860PRO"             ; product="860PRO"
          capacity=480                      ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.68                         ; ratedendurance=600 ;;
      *"860 PRO 1TB"*)
          device_model="860PRO"             ; product="860PRO"
          capacity=960                      ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.68                         ; ratedendurance=1200 ;;
      *"860 PRO 2TB"*)
          device_model="860PRO"             ; product="860PRO"
          capacity=1920                     ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.68                         ; ratedendurance=2400 ;;
      *"860 PRO 4TB"*)
          device_model="860PRO"             ; product="860PRO"
          capacity=3840                     ; vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.68                         ; ratedendurance=4800 ;;

      *"Samsung SSD 860"*)
          device_model="Samsung SSD 860"    ; product="860"
                                              vendor="Samsung"
          media="ssd"                       ; ff="sff"
          interface="sata" ;;

      *"MTFDKCC30T7TGR"*)
          device_model="MTFDKCC30T7TGR"     ; product="6500 ION"
          capacity=30720                    ; vendor="Micron"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=0.3

                                              ocp=1 ;;
      # ---- 6600 ION (Gen5 QLC).
      #
      # THE IU BREAK IS AT 61.44TB, not at 245.76TB. From the 6600 ION product brief
      # Rev. B 05/2026 (CCM004-1681249710-11811), "Endurance by Workload" table:
      #
      #                            30.72TB      61.44 / 122.88 / 245.76TB
      #   100% 128KB sequential    1.0 SDWPD    1.0 SDWPD
      #   100% 16KB random write   0.3 RDWPD    0.3 RDWPD
      #   100% 4KB  random write   0.3 RDWPD    0.075 RDWPD   <-- 4x penalty
      #   Indirection unit         4KB          16KB
      #
      # The 4K-random endurance collapse lands on the same boundary as the IU change,
      # which is what confirms the merged-cell reading. Consequence: only the
      # 30.72TB part is a 4K-IU drive; everything larger needs min_alloc_size matched
      # to 16K, and its 4K-random endurance is a quarter of the small part's.
      #
      # dwpd uses the 16KB-random figure (0.3), matching each drive's native IU, which
      # is the honest basis for a Ceph OSD. ratedendurance = capacity x dwpd x 365 x 5,
      # marked derived -- Micron publishes DWPD here, not TBW.
      # PN decode from the brief: MTFDL{FF}{cap}QHF-1BQ{sector}{fw}{ext};
      # FF AL=U.2 15mm, BQ=E3.S 1T, BR=E3.L; fw J=non-SED, D=SED (TCG Opal).
      *"MTFDLAL30T7QHF"*|*"MTFDLBQ30T7QHF"*|*"MTFDLBR30T7QHF"*)
          device_model="MTFDL_30T7QHF"      ; product="6600 ION"
          capacity=30720                    ; vendor="Micron"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=0.3                          ; ratedendurance=16819
                                              iu=4 ;;
      *"MTFDLAL61T4QHF"*|*"MTFDLBQ61T4QHF"*|*"MTFDLBR61T4QHF"*)
          device_model="MTFDL_61T4QHF"      ; product="6600 ION"
          capacity=61440                    ; vendor="Micron"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=0.3                          ; ratedendurance=33638
                                              iu=16 ;;
      *"MTFDLAL122T8QHF"*|*"MTFDLBQ122T8QHF"*|*"MTFDLBR122T8QHF"*)
          device_model="MTFDL_122T8QHF"     ; product="6600 ION"
          capacity=122880                   ; vendor="Micron"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=0.3                          ; ratedendurance=67277
                                              iu=16 ;;
      *"MTFDLAL245T8QHF"*|*"MTFDLBQ245T8QHF"*|*"MTFDLBR245T8QHF"*)
          device_model="MTFDL_245T8QHF"     ; product="6600 ION"
          capacity=245760                   ; vendor="Micron"
          media="ssd"                       ; ff="e3.l"
          interface="nvme"                  ; pcie_gen=5
          dwpd=0.3                          ; ratedendurance=134554
                                              iu=16 ;;
      *"MTFDDAV240TDU"* )
          device_model="MTFDDAV240TDU"      ; product="5300"
          capacity=240                      ; vendor="Micron"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1.0 ;;
      # high endurance
      *"MTFDDAK960TDN"*)
          device_model="MTFDDAK960TDN"      ; product="5200MAX"
          capacity=960                      ; vendor="Micron"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=5.0 ;;
      *"MTFDDAK480TDC"*)
          device_model="MTFDDAK480TDC"      ; product="5200ECO"
          capacity=480                      ; vendor="Micron"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.8 ;;
      *"MTFDDAK7T6TDC"*)
          device_model="MTFDDAK7T6TDC"      ; product="5200ECO"
          capacity=7680                     ; vendor="Micron"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1.0 ;;
      # 5100 ECO, not PRO: the Micron 5100 datasheet (5100_series_SSD_disti.pdf Rev. C
      # 08/17) part number chart decodes BY = 5100 ECO, CB = PRO, CC = MAX.
      # ratedendurance is Table 9 "Drive Lifetime", 3840GB ECO = 6,400 TB at 100% random
      # aligned 4KB writes. dwpd is left unset: the product brief gives ECO only a
      # family-level "<1" DWPD class, so the 1.0 previously here was the PRO class.
      *"MTFDDAK3T8TBY"*)
          device_model="MTFDDAK3T8TBY"      ; product="5100ECO"
          capacity=3840                     ; vendor="Micron"
          media="ssd"                       ; ff="sff"
          interface="sata"
                                              ratedendurance=6400 ;;
      # 5100 PRO M.2 2280, per the Micron 5100 datasheet (5100_series_SSD_disti.pdf
      # Rev. C 08/17) part number chart: AV = M.2 (80mm x 22mm), CB = 5100 PRO.
      # ratedendurance is OPERATOR-SUPPLIED (1 DWPD x 5y = 1752 TB), deliberately below
      # the datasheet's 4,400 TB (Table 9, 960GB PRO, about 2.5 DWPD).
      # dwpd is left unset: Micron publishes only a family-level "1-3 DWPD" class for
      # PRO, with no per-capacity figure or warranty term.
      *"MTFDDAV960TCB"*)
          device_model="MTFDDAV960TCB"      ; product="5100PRO"
          capacity=960                      ; vendor="Micron"
          media="ssd"                       ; ff="m.2"
          interface="sata"
                                              ratedendurance=1752 ;;
      *"MTFDDAK7T6QDE"*)
          device_model="MTFDDAK7T6QDE"      ; product="5210ION"
          capacity=7680                     ; vendor="Micron"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.8 ;;
      *"KCM6XRUL15T3"*)
          device_model="KCM6XRUL15T3"       ; product="CM6-R"
          capacity=15360                    ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1.0                          ; ratedendurance=28032

          variant="sie-ise" ;;
      # DO NOT "normalize" variant to "sed" here. Position 5 of the part number is the
      # security variant; 'D' is SED on size-band evidence only and has never been
      # confirmed against a Kioxia datasheet. Firmware images are variant-specific, so an
      # explicitly unrecognized value makes firmware tooling fail closed instead of
      # falling back to the SIE image and flashing the wrong one.
      *"KCM6DRUL15T3"*)
          device_model="KCM6DRUL15T3"       ; product="CM6-R"
          capacity=15360                    ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1.0                          ; ratedendurance=28032

          variant="sed-unverified" ;;
      *"KCM6XRUL7T68"*)
          device_model="KCM6XRUL7T68"       ; product="CM6-R"
          capacity=7680                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1.0                          ; ratedendurance=14016

          variant="sie-ise" ;;
      *"KCD8XPUG30T7"*)
          device_model="KCD8XPUG30T7"       ; product="CD8P-R"
          capacity=30720                    ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1.0                          ; ratedendurance=56064

                                              ocp=1 ;;
      # The SED sibling of the row above. A replacement can arrive as this part even
      # where the original was the SIE `X', so both spellings can be in service on the
      # same host. Identical silicon: tnvmcap 30720827326464 on both, same sanicap
      # 0xa0000003, same OCP 0xC0 log, both trained Gen5 x4; the datasheet gives both
      # 1 DWPD, so ratedendurance is the same derived 30720 x 1 x 365 x 5.
      # Needed even though `*KCD8[1XD]PUG30T7*' below already matches the model string:
      # that broader arm sets neither `device_model' nor `ocp', which costs this part
      # the vendor-prefix normalization (it reports as "KIOXIA KCD8DPUG30T7", splitting
      # the family in any `by (device_model)' query) and all 21 `smartmon_nvme_ocp_*' /
      # `smartmon_nvme_vs_*' series the `X' part publishes -- including nand-vs-host
      # bytes, which is the write-amplification input.
      # variant=sed is measured, not inferred: a TCG Level-0 Discovery
      # (`nvme security-recv --secp=1 --spsp=1') is accepted by this part and rejected by
      # the `X' with "Invalid Field in Command", and its oacs reads 0x6df against the
      # X's 0x2df. Matches the [XD] axis documented on the CD9P/CD8P blocks below.
      *"KCD8DPUG30T7"*)
          device_model="KCD8DPUG30T7"       ; product="CD8P-R"
          capacity=30720                    ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1.0                          ; ratedendurance=56064
          variant="sed"                     ; ocp=1 ;;

      # --- In the arms from here to the next rule, capacity/ff/interface are from the
      # part number and reported size; product labels are conservative; ratedendurance
      # is unset unless a datasheet figure was verified. 7450 PRO 960GB M.2 22110.
      # 1700 TB from the 7450 tech prod spec
      # (Rev. C 02/2026) Table 3, PRO 960GB row, column "4K Random Total Bytes Written
      # (TB)". That spec publishes BOTH bases side by side -- the 128K sequential column
      # gives 6400 TB for the same part, 3.8x higher. Take the random one: small-block
      # writes dominate, and the sequential figure would overstate wear life by nearly 4x.
      *"MTFDKBG960TFR"*)
          device_model="MTFDKBG960TFR"      ; product="7450 PRO"
          capacity=960                      ; vendor="Micron"
          media="ssd"                       ; ff="m.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1.0                          ; ratedendurance=1700 ;;
      # 7500 PRO, not 7450: this part reports firmware E3MQ005, which is the 7500
      # release (the 7450's is E2MU300), and the TG* suffix is the 2023+ generation;
      # the 7450s are TFR (MTFDKBG960TFR).
      # 14016 TB from the 7500 tech prod spec Rev. A 10/2023, Table 3 "Total Bytes
      # Written", PRO 7680GB row. That column is "4K Random Total Bytes Written" and
      # note 2 states it assumes a 100% random aligned 4KB write workload -- i.e. already
      # the random basis the IO blender demands, so it needs no adjustment.
      *"MTFDKCC7T6TGP"*)
          device_model="MTFDKCC7T6TGP"      ; product="7500 PRO"
          capacity=7680                     ; vendor="Micron"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1.0                          ; ratedendurance=14016

                                              ocp=1 ;;
      *"Micron_9300_MTFDHAL7T6TDP"*)
          device_model="MTFDHAL7T6TDP"      ; product="9300"
          capacity=7680                     ; vendor="Micron"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3 ;;
      # iu=16: the P5336 is 16KB indirection unit at ALL capacities, unlike the P5316's
      # 64KB. Do not infer IU from the endurance workload -- the 122.88TB spec rates
      # endurance at "0.6 DWPD (32K RW)", which is the test workload, not the IU.
      # ratedendurance left unset: the spec we hold covers the 122.88TB part
      # (134.3 PBW); there is no published figure for 61.44TB.
      *"SBFPF2BV614T"*)
          device_model="SBFPF2BV614T"       ; product="P5336"
          capacity=61440                    ; vendor="Solidigm"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4

                                              iu=16 ;;
      *"MZWLO1T9HCJR"*)
          device_model="MZWLO1T9HCJR"       ; product="PM1743"
          capacity=1920                     ; vendor="Samsung"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5


                                              ocp=1 ;;
      *"MZWLO3T8HCLS"*)
          device_model="MZWLO3T8HCLS"       ; product="PM1743"
          capacity=3840                     ; vendor="Samsung"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5


                                              ocp=1 ;;
      *"MZQLW1T9HMJP"*)
          device_model="MZQLW1T9HMJP"       ; product="PM1725b"
          capacity=1920                     ; vendor="Samsung"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3 ;;
      # ------------------------------------------------------------------------------
      # Seagate Nytro / WD-SanDisk Ultrastar / Kingston DC -- listed so that each is
      # recognized instead of counting toward device_sku_unrecognized.
      # Figures are from each vendor's published datasheets.
      #
      # Endurance basis differs by vendor and the numbers are NOT comparable as-is:
      #   WD       explicit random -- "4KiB 100% random write and JESD 219 workloads
      #            over 5 years". Use as-is.
      #   Kingston JESD219A Enterprise. NOTE DC2000B is internally inconsistent: its TBW
      #            comes from the JEDEC *Client* workload while its DWPD comes from
      #            Enterprise, so its 175/350/700 figures are not comparable to the rest.
      #   Seagate  "Method 2: TBW (per JEDEC JESD218)" -- never says random or
      #            sequential. Weaker evidence than the WD numbers; treat as indicative.
      #            SN861 says only "NAND Endurance." and publishes no TBW at all.
      # Values here are the published PB figure x1000, i.e. a unit conversion of a
      # stated number, not a derivation. Blank ratedendurance means the vendor
      # published none -- WD dropped the TBW row on SN650/SN655/SN861 entirely.
      #
      # iu: only Seagate publishes one, as "Map Unit Size = 4096B" in the Nytro
      # 5050/5060 product manuals. WD and Kingston publish nothing equivalent anywhere,
      # so those rows leave it empty -- empty means unknown, never assume 4K.
      #
      # PATTERN TRAP: Seagate reuses base MPNs across generations and only the TRAILING
      # digit separates them -- XP15360SE70065 is a Gen4 Nytro 5350S but XP15360SE70006
      # is a Gen5 5360H. The full model string is matched, so this is safe here, but any
      # future glob must anchor that last character.
      # ------------------------------------------------------------------------------
      *"XP12800LE70005"*)
          device_model="XP12800LE70005"     ; product="Nytro 5550H"
          capacity=12800                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=70000
                                              iu=4
          variant="Standard" ;;
      *"XP12800LE70015"*)
          device_model="XP12800LE70015"     ; product="Nytro 5550H"
          capacity=12800                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=70000
                                              iu=4
          variant="SED" ;;
      *"XP12800LE70025"*)
          device_model="XP12800LE70025"     ; product="Nytro 5550H"
          capacity=12800                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=70000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP6400LE70005"*)
          device_model="XP6400LE70005"      ; product="Nytro 5550H"
          capacity=6400                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=35000
                                              iu=4
          variant="Standard" ;;
      *"XP6400LE70015"*)
          device_model="XP6400LE70015"      ; product="Nytro 5550H"
          capacity=6400                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=35000
                                              iu=4
          variant="SED" ;;
      *"XP6400LE70025"*)
          device_model="XP6400LE70025"      ; product="Nytro 5550H"
          capacity=6400                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=35000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP3200LE70005"*)
          device_model="XP3200LE70005"      ; product="Nytro 5550H"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=17000
                                              iu=4
          variant="Standard" ;;
      *"XP3200LE70015"*)
          device_model="XP3200LE70015"      ; product="Nytro 5550H"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=17000
                                              iu=4
          variant="SED" ;;
      *"XP3200LE70025"*)
          device_model="XP3200LE70025"      ; product="Nytro 5550H"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=17000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP1600LE70005"*)
          device_model="XP1600LE70005"      ; product="Nytro 5550H"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=8700
                                              iu=4
          variant="Standard" ;;
      *"XP1600LE70015"*)
          device_model="XP1600LE70015"      ; product="Nytro 5550H"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=8700
                                              iu=4
          variant="SED" ;;
      *"XP1600LE70025"*)
          device_model="XP1600LE70025"      ; product="Nytro 5550H"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=8700
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP800LE70005"*)
          device_model="XP800LE70005"       ; product="Nytro 5550H"
          capacity=800                      ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=4300
                                              iu=4
          variant="Standard" ;;
      *"XP800LE70015"*)
          device_model="XP800LE70015"       ; product="Nytro 5550H"
          capacity=800                      ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=4300
                                              iu=4
          variant="SED" ;;
      *"XP800LE70025"*)
          device_model="XP800LE70025"       ; product="Nytro 5550H"
          capacity=800                      ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=4300
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP15360SE70005"*)
          device_model="XP15360SE70005"     ; product="Nytro 5350H"
          capacity=15360                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=28000
                                              iu=4
          variant="Standard" ;;
      *"XP15360SE70015"*)
          device_model="XP15360SE70015"     ; product="Nytro 5350H"
          capacity=15360                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=28000
                                              iu=4
          variant="SED" ;;
      *"XP15360SE70025"*)
          device_model="XP15360SE70025"     ; product="Nytro 5350H"
          capacity=15360                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=28000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP7680SE70005"*)
          device_model="XP7680SE70005"      ; product="Nytro 5350H"
          capacity=7680                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=14000
                                              iu=4
          variant="Standard" ;;
      *"XP7680SE70015"*)
          device_model="XP7680SE70015"      ; product="Nytro 5350H"
          capacity=7680                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=14000
                                              iu=4
          variant="SED" ;;
      *"XP7680SE70025"*)
          device_model="XP7680SE70025"      ; product="Nytro 5350H"
          capacity=7680                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=14000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP3840SE70005"*)
          device_model="XP3840SE70005"      ; product="Nytro 5350H"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=7000
                                              iu=4
          variant="Standard" ;;
      *"XP3840SE70015"*)
          device_model="XP3840SE70015"      ; product="Nytro 5350H"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=7000
                                              iu=4
          variant="SED" ;;
      *"XP3840SE70025"*)
          device_model="XP3840SE70025"      ; product="Nytro 5350H"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=7000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP1920SE70005"*)
          device_model="XP1920SE70005"      ; product="Nytro 5350H"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=3500
                                              iu=4
          variant="Standard" ;;
      *"XP1920SE70015"*)
          device_model="XP1920SE70015"      ; product="Nytro 5350H"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=3500
                                              iu=4
          variant="SED" ;;
      *"XP1920SE70025"*)
          device_model="XP1920SE70025"      ; product="Nytro 5350H"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=3500
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP12800LE70035"*)
          device_model="XP12800LE70035"     ; product="Nytro 5550M"
          capacity=12800                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=70000
                                              iu=4
          variant="Standard" ;;
      *"XP12800LE70045"*)
          device_model="XP12800LE70045"     ; product="Nytro 5550M"
          capacity=12800                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=70000
                                              iu=4
          variant="SED" ;;
      *"XP12800LE70055"*)
          device_model="XP12800LE70055"     ; product="Nytro 5550M"
          capacity=12800                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=70000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP6400LE70035"*)
          device_model="XP6400LE70035"      ; product="Nytro 5550M"
          capacity=6400                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=35000
                                              iu=4
          variant="Standard" ;;
      *"XP6400LE70045"*)
          device_model="XP6400LE70045"      ; product="Nytro 5550M"
          capacity=6400                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=35000
                                              iu=4
          variant="SED" ;;
      *"XP6400LE70055"*)
          device_model="XP6400LE70055"      ; product="Nytro 5550M"
          capacity=6400                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=35000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP3200LE70035"*)
          device_model="XP3200LE70035"      ; product="Nytro 5550M"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=17000
                                              iu=4
          variant="Standard" ;;
      *"XP3200LE70045"*)
          device_model="XP3200LE70045"      ; product="Nytro 5550M"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=17000
                                              iu=4
          variant="SED" ;;
      *"XP3200LE70055"*)
          device_model="XP3200LE70055"      ; product="Nytro 5550M"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=17000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP1600LE70035"*)
          device_model="XP1600LE70035"      ; product="Nytro 5550M"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=8700
                                              iu=4
          variant="Standard" ;;
      *"XP1600LE70045"*)
          device_model="XP1600LE70045"      ; product="Nytro 5550M"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=8700
                                              iu=4
          variant="SED" ;;
      *"XP1600LE70055"*)
          device_model="XP1600LE70055"      ; product="Nytro 5550M"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=8700
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP800LE70035"*)
          device_model="XP800LE70035"       ; product="Nytro 5550M"
          capacity=800                      ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=4300
                                              iu=4
          variant="Standard" ;;
      *"XP800LE70045"*)
          device_model="XP800LE70045"       ; product="Nytro 5550M"
          capacity=800                      ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=4300
                                              iu=4
          variant="SED" ;;
      *"XP800LE70055"*)
          device_model="XP800LE70055"       ; product="Nytro 5550M"
          capacity=800                      ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=4300
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP15360SE70035"*)
          device_model="XP15360SE70035"     ; product="Nytro 5350M"
          capacity=15360                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=28000
                                              iu=4
          variant="Standard" ;;
      *"XP15360SE70045"*)
          device_model="XP15360SE70045"     ; product="Nytro 5350M"
          capacity=15360                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=28000
                                              iu=4
          variant="SED" ;;
      *"XP15360SE70055"*)
          device_model="XP15360SE70055"     ; product="Nytro 5350M"
          capacity=15360                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=28000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP7680SE70035"*)
          device_model="XP7680SE70035"      ; product="Nytro 5350M"
          capacity=7680                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=14000
                                              iu=4
          variant="Standard" ;;
      *"XP7680SE70045"*)
          device_model="XP7680SE70045"      ; product="Nytro 5350M"
          capacity=7680                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=14000
                                              iu=4
          variant="SED" ;;
      *"XP7680SE70055"*)
          device_model="XP7680SE70055"      ; product="Nytro 5350M"
          capacity=7680                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=14000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP3840SE70035"*)
          device_model="XP3840SE70035"      ; product="Nytro 5350M"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=7000
                                              iu=4
          variant="Standard" ;;
      *"XP3840SE70045"*)
          device_model="XP3840SE70045"      ; product="Nytro 5350M"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=7000
                                              iu=4
          variant="SED" ;;
      *"XP3840SE70055"*)
          device_model="XP3840SE70055"      ; product="Nytro 5350M"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=7000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP1920SE70035"*)
          device_model="XP1920SE70035"      ; product="Nytro 5350M"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=3500
                                              iu=4
          variant="Standard" ;;
      *"XP1920SE70045"*)
          device_model="XP1920SE70045"      ; product="Nytro 5350M"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=3500
                                              iu=4
          variant="SED" ;;
      *"XP1920SE70055"*)
          device_model="XP1920SE70055"      ; product="Nytro 5350M"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=3500
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP6400LE10005"*)
          device_model="XP6400LE10005"      ; product="Nytro 5550M"
          capacity=6400                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=35000
                                              iu=4
          variant="Standard" ;;
      *"XP6400LE10015"*)
          device_model="XP6400LE10015"      ; product="Nytro 5550M"
          capacity=6400                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=35000
                                              iu=4
          variant="SED" ;;
      *"XP6400LE10025"*)
          device_model="XP6400LE10025"      ; product="Nytro 5550M"
          capacity=6400                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=35000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP3200LE10005"*)
          device_model="XP3200LE10005"      ; product="Nytro 5550M"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=17000
                                              iu=4
          variant="Standard" ;;
      *"XP3200LE10015"*)
          device_model="XP3200LE10015"      ; product="Nytro 5550M"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=17000
                                              iu=4
          variant="SED" ;;
      *"XP3200LE10025"*)
          device_model="XP3200LE10025"      ; product="Nytro 5550M"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=17000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP1600LE10005"*)
          device_model="XP1600LE10005"      ; product="Nytro 5550M"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=8700
                                              iu=4
          variant="Standard" ;;
      *"XP1600LE10015"*)
          device_model="XP1600LE10015"      ; product="Nytro 5550M"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=8700
                                              iu=4
          variant="SED" ;;
      *"XP1600LE10025"*)
          device_model="XP1600LE10025"      ; product="Nytro 5550M"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=8700
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP800LE10005"*)
          device_model="XP800LE10005"       ; product="Nytro 5550M"
          capacity=800                      ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=4300
                                              iu=4
          variant="Standard" ;;
      *"XP800LE10015"*)
          device_model="XP800LE10015"       ; product="Nytro 5550M"
          capacity=800                      ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=4300
                                              iu=4
          variant="SED" ;;
      *"XP800LE10025"*)
          device_model="XP800LE10025"       ; product="Nytro 5550M"
          capacity=800                      ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=4300
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP7680SE10005"*)
          device_model="XP7680SE10005"      ; product="Nytro 5350M"
          capacity=7680                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=14000
                                              iu=4
          variant="Standard" ;;
      *"XP7680SE10015"*)
          device_model="XP7680SE10015"      ; product="Nytro 5350M"
          capacity=7680                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=14000
                                              iu=4
          variant="SED" ;;
      *"XP7680SE10025"*)
          device_model="XP7680SE10025"      ; product="Nytro 5350M"
          capacity=7680                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=14000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP3840SE10005"*)
          device_model="XP3840SE10005"      ; product="Nytro 5350M"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=7000
                                              iu=4
          variant="Standard" ;;
      *"XP3840SE10015"*)
          device_model="XP3840SE10015"      ; product="Nytro 5350M"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=7000
                                              iu=4
          variant="SED" ;;
      *"XP3840SE10025"*)
          device_model="XP3840SE10025"      ; product="Nytro 5350M"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=7000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP1920SE10005"*)
          device_model="XP1920SE10005"      ; product="Nytro 5350M"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=3500
                                              iu=4
          variant="Standard" ;;
      *"XP1920SE10015"*)
          device_model="XP1920SE10015"      ; product="Nytro 5350M"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=3500
                                              iu=4
          variant="SED" ;;
      *"XP1920SE10025"*)
          device_model="XP1920SE10025"      ; product="Nytro 5350M"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=3500
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP15360SE70065"*)
          device_model="XP15360SE70065"     ; product="Nytro 5350S"
          capacity=15360                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=28000
                                              iu=4
          variant="Standard" ;;
      *"XP15360SE70075"*)
          device_model="XP15360SE70075"     ; product="Nytro 5350S"
          capacity=15360                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=28000
                                              iu=4
          variant="SED" ;;
      *"XP7680SE70065"*)
          device_model="XP7680SE70065"      ; product="Nytro 5350S"
          capacity=7680                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=14000
                                              iu=4
          variant="Standard" ;;
      *"XP7680SE70075"*)
          device_model="XP7680SE70075"      ; product="Nytro 5350S"
          capacity=7680                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=14000
                                              iu=4
          variant="SED" ;;
      *"XP3840SE70065"*)
          device_model="XP3840SE70065"      ; product="Nytro 5350S"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=7000
                                              iu=4
          variant="Standard" ;;
      *"XP3840SE70075"*)
          device_model="XP3840SE70075"      ; product="Nytro 5350S"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=7000
                                              iu=4
          variant="SED" ;;
      *"XP1920SE70065"*)
          device_model="XP1920SE70065"      ; product="Nytro 5350S"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=3500
                                              iu=4
          variant="Standard" ;;
      *"XP1920SE70075"*)
          device_model="XP1920SE70075"      ; product="Nytro 5350S"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=3500
                                              iu=4
          variant="SED" ;;
      *"XP25600LE70006"*)
          device_model="XP25600LE70006"     ; product="Nytro 5560H"
          capacity=25600                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=140000
                                              iu=4
          variant="ISE" ;;
      *"XP25600LE70016"*)
          device_model="XP25600LE70016"     ; product="Nytro 5560H"
          capacity=25600                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=140000
                                              iu=4
          variant="SED" ;;
      *"XP25600LE70026"*)
          device_model="XP25600LE70026"     ; product="Nytro 5560H"
          capacity=25600                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=140000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP12800LE70006"*)
          device_model="XP12800LE70006"     ; product="Nytro 5560H"
          capacity=12800                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=70000
                                              iu=4
          variant="ISE" ;;
      *"XP12800LE70016"*)
          device_model="XP12800LE70016"     ; product="Nytro 5560H"
          capacity=12800                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=70000
                                              iu=4
          variant="SED" ;;
      *"XP12800LE70026"*)
          device_model="XP12800LE70026"     ; product="Nytro 5560H"
          capacity=12800                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=70000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP6400LE70006"*)
          device_model="XP6400LE70006"      ; product="Nytro 5560H"
          capacity=6400                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=35000
                                              iu=4
          variant="ISE" ;;
      *"XP6400LE70016"*)
          device_model="XP6400LE70016"      ; product="Nytro 5560H"
          capacity=6400                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=35000
                                              iu=4
          variant="SED" ;;
      *"XP6400LE70026"*)
          device_model="XP6400LE70026"      ; product="Nytro 5560H"
          capacity=6400                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=35000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP3200LE70006"*)
          device_model="XP3200LE70006"      ; product="Nytro 5560H"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=17500
                                              iu=4
          variant="ISE" ;;
      *"XP3200LE70016"*)
          device_model="XP3200LE70016"      ; product="Nytro 5560H"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=17500
                                              iu=4
          variant="SED" ;;
      *"XP3200LE70026"*)
          device_model="XP3200LE70026"      ; product="Nytro 5560H"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=17500
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP1600LE70006"*)
          device_model="XP1600LE70006"      ; product="Nytro 5560H"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=8700
                                              iu=4
          variant="ISE" ;;
      *"XP1600LE70016"*)
          device_model="XP1600LE70016"      ; product="Nytro 5560H"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=8700
                                              iu=4
          variant="SED" ;;
      *"XP1600LE70026"*)
          device_model="XP1600LE70026"      ; product="Nytro 5560H"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=8700
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP30720SE70006"*)
          device_model="XP30720SE70006"     ; product="Nytro 5360H"
          capacity=30720                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=56000
                                              iu=4
          variant="ISE" ;;
      *"XP30720SE70016"*)
          device_model="XP30720SE70016"     ; product="Nytro 5360H"
          capacity=30720                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=56000
                                              iu=4
          variant="SED" ;;
      *"XP30720SE70026"*)
          device_model="XP30720SE70026"     ; product="Nytro 5360H"
          capacity=30720                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=56000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP15360SE70006"*)
          device_model="XP15360SE70006"     ; product="Nytro 5360H"
          capacity=15360                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=28000
                                              iu=4
          variant="ISE" ;;
      *"XP15360SE70016"*)
          device_model="XP15360SE70016"     ; product="Nytro 5360H"
          capacity=15360                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=28000
                                              iu=4
          variant="SED" ;;
      *"XP15360SE70026"*)
          device_model="XP15360SE70026"     ; product="Nytro 5360H"
          capacity=15360                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=28000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP7680SE70006"*)
          device_model="XP7680SE70006"      ; product="Nytro 5360H"
          capacity=7680                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14000
                                              iu=4
          variant="ISE" ;;
      *"XP7680SE70016"*)
          device_model="XP7680SE70016"      ; product="Nytro 5360H"
          capacity=7680                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14000
                                              iu=4
          variant="SED" ;;
      *"XP7680SE70026"*)
          device_model="XP7680SE70026"      ; product="Nytro 5360H"
          capacity=7680                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP3840SE70006"*)
          device_model="XP3840SE70006"      ; product="Nytro 5360H"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7000
                                              iu=4
          variant="ISE" ;;
      *"XP3840SE70016"*)
          device_model="XP3840SE70016"      ; product="Nytro 5360H"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7000
                                              iu=4
          variant="SED" ;;
      *"XP3840SE70026"*)
          device_model="XP3840SE70026"      ; product="Nytro 5360H"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP1920SE70006"*)
          device_model="XP1920SE70006"      ; product="Nytro 5360H"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=3500
                                              iu=4
          variant="ISE" ;;
      *"XP1920SE70016"*)
          device_model="XP1920SE70016"      ; product="Nytro 5360H"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=3500
                                              iu=4
          variant="SED" ;;
      *"XP1920SE70026"*)
          device_model="XP1920SE70026"      ; product="Nytro 5360H"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=3500
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP25600LE70036"*)
          device_model="XP25600LE70036"     ; product="Nytro 5560S"
          capacity=25600                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=140000
                                              iu=4
          variant="ISE" ;;
      *"XP25600LE70046"*)
          device_model="XP25600LE70046"     ; product="Nytro 5560S"
          capacity=25600                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=140000
                                              iu=4
          variant="SED" ;;
      *"XP25600LE70056"*)
          device_model="XP25600LE70056"     ; product="Nytro 5560S"
          capacity=25600                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=140000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP12800LE70036"*)
          device_model="XP12800LE70036"     ; product="Nytro 5560S"
          capacity=12800                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=70000
                                              iu=4
          variant="ISE" ;;
      *"XP12800LE70046"*)
          device_model="XP12800LE70046"     ; product="Nytro 5560S"
          capacity=12800                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=70000
                                              iu=4
          variant="SED" ;;
      *"XP12800LE70056"*)
          device_model="XP12800LE70056"     ; product="Nytro 5560S"
          capacity=12800                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=70000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP6400LE70036"*)
          device_model="XP6400LE70036"      ; product="Nytro 5560S"
          capacity=6400                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=35000
                                              iu=4
          variant="ISE" ;;
      *"XP6400LE70046"*)
          device_model="XP6400LE70046"      ; product="Nytro 5560S"
          capacity=6400                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=35000
                                              iu=4
          variant="SED" ;;
      *"XP6400LE70056"*)
          device_model="XP6400LE70056"      ; product="Nytro 5560S"
          capacity=6400                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=35000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP3200LE70036"*)
          device_model="XP3200LE70036"      ; product="Nytro 5560S"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=17500
                                              iu=4
          variant="ISE" ;;
      *"XP3200LE70046"*)
          device_model="XP3200LE70046"      ; product="Nytro 5560S"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=17500
                                              iu=4
          variant="SED" ;;
      *"XP3200LE70056"*)
          device_model="XP3200LE70056"      ; product="Nytro 5560S"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=17500
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP1600LE70036"*)
          device_model="XP1600LE70036"      ; product="Nytro 5560S"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=8700
                                              iu=4
          variant="ISE" ;;
      *"XP1600LE70046"*)
          device_model="XP1600LE70046"      ; product="Nytro 5560S"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=8700
                                              iu=4
          variant="SED" ;;
      *"XP1600LE70056"*)
          device_model="XP1600LE70056"      ; product="Nytro 5560S"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=8700
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP30720SE70036"*)
          device_model="XP30720SE70036"     ; product="Nytro 5360S"
          capacity=30720                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=56000
                                              iu=4
          variant="ISE" ;;
      *"XP30720SE70046"*)
          device_model="XP30720SE70046"     ; product="Nytro 5360S"
          capacity=30720                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=56000
                                              iu=4
          variant="SED" ;;
      *"XP30720SE70056"*)
          device_model="XP30720SE70056"     ; product="Nytro 5360S"
          capacity=30720                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=56000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP15360SE70036"*)
          device_model="XP15360SE70036"     ; product="Nytro 5360S"
          capacity=15360                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=28000
                                              iu=4
          variant="ISE" ;;
      *"XP15360SE70046"*)
          device_model="XP15360SE70046"     ; product="Nytro 5360S"
          capacity=15360                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=28000
                                              iu=4
          variant="SED" ;;
      *"XP15360SE70056"*)
          device_model="XP15360SE70056"     ; product="Nytro 5360S"
          capacity=15360                    ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=28000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP7680SE70036"*)
          device_model="XP7680SE70036"      ; product="Nytro 5360S"
          capacity=7680                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14000
                                              iu=4
          variant="ISE" ;;
      *"XP7680SE70046"*)
          device_model="XP7680SE70046"      ; product="Nytro 5360S"
          capacity=7680                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14000
                                              iu=4
          variant="SED" ;;
      *"XP7680SE70056"*)
          device_model="XP7680SE70056"      ; product="Nytro 5360S"
          capacity=7680                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP3840SE70036"*)
          device_model="XP3840SE70036"      ; product="Nytro 5360S"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7000
                                              iu=4
          variant="ISE" ;;
      *"XP3840SE70046"*)
          device_model="XP3840SE70046"      ; product="Nytro 5360S"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7000
                                              iu=4
          variant="SED" ;;
      *"XP3840SE70056"*)
          device_model="XP3840SE70056"      ; product="Nytro 5360S"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP1920SE70036"*)
          device_model="XP1920SE70036"      ; product="Nytro 5360S"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=3500
                                              iu=4
          variant="ISE" ;;
      *"XP1920SE70046"*)
          device_model="XP1920SE70046"      ; product="Nytro 5360S"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=3500
                                              iu=4
          variant="SED" ;;
      *"XP1920SE70056"*)
          device_model="XP1920SE70056"      ; product="Nytro 5360S"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=3500
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP12800LEC0006"*)
          device_model="XP12800LEC0006"     ; product="Nytro 5560H"
          capacity=12800                    ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=70000
                                              iu=4
          variant="ISE" ;;
      *"XP12800LEC0016"*)
          device_model="XP12800LEC0016"     ; product="Nytro 5560H"
          capacity=12800                    ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=70000
                                              iu=4
          variant="SED" ;;
      *"XP12800LEC0026"*)
          device_model="XP12800LEC0026"     ; product="Nytro 5560H"
          capacity=12800                    ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=70000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP6400LEC0006"*)
          device_model="XP6400LEC0006"      ; product="Nytro 5560H"
          capacity=6400                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=35000
                                              iu=4
          variant="ISE" ;;
      *"XP6400LEC0016"*)
          device_model="XP6400LEC0016"      ; product="Nytro 5560H"
          capacity=6400                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=35000
                                              iu=4
          variant="SED" ;;
      *"XP6400LEC0026"*)
          device_model="XP6400LEC0026"      ; product="Nytro 5560H"
          capacity=6400                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=35000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP3200LEC0006"*)
          device_model="XP3200LEC0006"      ; product="Nytro 5560H"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=17500
                                              iu=4
          variant="ISE" ;;
      *"XP3200LEC0016"*)
          device_model="XP3200LEC0016"      ; product="Nytro 5560H"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=17500
                                              iu=4
          variant="SED" ;;
      *"XP3200LEC0026"*)
          device_model="XP3200LEC0026"      ; product="Nytro 5560H"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=17500
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP1600LEC0006"*)
          device_model="XP1600LEC0006"      ; product="Nytro 5560H"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=8700
                                              iu=4
          variant="ISE" ;;
      *"XP1600LEC0016"*)
          device_model="XP1600LEC0016"      ; product="Nytro 5560H"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=8700
                                              iu=4
          variant="SED" ;;
      *"XP1600LEC0026"*)
          device_model="XP1600LEC0026"      ; product="Nytro 5560H"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=8700
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP15360SEC0006"*)
          device_model="XP15360SEC0006"     ; product="Nytro 5360H"
          capacity=15360                    ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=28000
                                              iu=4
          variant="ISE" ;;
      *"XP15360SEC0016"*)
          device_model="XP15360SEC0016"     ; product="Nytro 5360H"
          capacity=15360                    ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=28000
                                              iu=4
          variant="SED" ;;
      *"XP15360SEC0026"*)
          device_model="XP15360SEC0026"     ; product="Nytro 5360H"
          capacity=15360                    ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=28000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP7680SEC0006"*)
          device_model="XP7680SEC0006"      ; product="Nytro 5360H"
          capacity=7680                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14000
                                              iu=4
          variant="ISE" ;;
      *"XP7680SEC0016"*)
          device_model="XP7680SEC0016"      ; product="Nytro 5360H"
          capacity=7680                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14000
                                              iu=4
          variant="SED" ;;
      *"XP7680SEC0026"*)
          device_model="XP7680SEC0026"      ; product="Nytro 5360H"
          capacity=7680                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP3840SEC0006"*)
          device_model="XP3840SEC0006"      ; product="Nytro 5360H"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7000
                                              iu=4
          variant="ISE" ;;
      *"XP3840SEC0016"*)
          device_model="XP3840SEC0016"      ; product="Nytro 5360H"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7000
                                              iu=4
          variant="SED" ;;
      *"XP3840SEC0026"*)
          device_model="XP3840SEC0026"      ; product="Nytro 5360H"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP1920SEC0006"*)
          device_model="XP1920SEC0006"      ; product="Nytro 5360H"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=3500
                                              iu=4
          variant="ISE" ;;
      *"XP1920SEC0016"*)
          device_model="XP1920SEC0016"      ; product="Nytro 5360H"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=3500
                                              iu=4
          variant="SED" ;;
      *"XP1920SEC0026"*)
          device_model="XP1920SEC0026"      ; product="Nytro 5360H"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=3500
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP12800LEC0076"*)
          device_model="XP12800LEC0076"     ; product="Nytro 5560S"
          capacity=12800                    ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=70000
                                              iu=4
          variant="ISE" ;;
      *"XP12800LEC0046"*)
          device_model="XP12800LEC0046"     ; product="Nytro 5560S"
          capacity=12800                    ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=70000
                                              iu=4
          variant="SED" ;;
      *"XP12800LEC0056"*)
          device_model="XP12800LEC0056"     ; product="Nytro 5560S"
          capacity=12800                    ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=70000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP6400LEC0076"*)
          device_model="XP6400LEC0076"      ; product="Nytro 5560S"
          capacity=6400                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=35000
                                              iu=4
          variant="ISE" ;;
      *"XP6400LEC0046"*)
          device_model="XP6400LEC0046"      ; product="Nytro 5560S"
          capacity=6400                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=35000
                                              iu=4
          variant="SED" ;;
      *"XP6400LEC0056"*)
          device_model="XP6400LEC0056"      ; product="Nytro 5560S"
          capacity=6400                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=35000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP3200LEC0076"*)
          device_model="XP3200LEC0076"      ; product="Nytro 5560S"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=17500
                                              iu=4
          variant="ISE" ;;
      *"XP3200LEC0046"*)
          device_model="XP3200LEC0046"      ; product="Nytro 5560S"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=17500
                                              iu=4
          variant="SED" ;;
      *"XP3200LEC0056"*)
          device_model="XP3200LEC0056"      ; product="Nytro 5560S"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=17500
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP1600LEC0076"*)
          device_model="XP1600LEC0076"      ; product="Nytro 5560S"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=8700
                                              iu=4
          variant="ISE" ;;
      *"XP1600LEC0046"*)
          device_model="XP1600LEC0046"      ; product="Nytro 5560S"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=8700
                                              iu=4
          variant="SED" ;;
      *"XP1600LEC0056"*)
          device_model="XP1600LEC0056"      ; product="Nytro 5560S"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=8700
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP15360SEC0076"*)
          device_model="XP15360SEC0076"     ; product="Nytro 5360S"
          capacity=15360                    ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=28000
                                              iu=4
          variant="ISE" ;;
      *"XP15360SEC0046"*)
          device_model="XP15360SEC0046"     ; product="Nytro 5360S"
          capacity=15360                    ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=28000
                                              iu=4
          variant="SED" ;;
      *"XP15360SEC0056"*)
          device_model="XP15360SEC0056"     ; product="Nytro 5360S"
          capacity=15360                    ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=28000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP7680SEC0076"*)
          device_model="XP7680SEC0076"      ; product="Nytro 5360S"
          capacity=7680                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14000
                                              iu=4
          variant="ISE" ;;
      *"XP7680SEC0046"*)
          device_model="XP7680SEC0046"      ; product="Nytro 5360S"
          capacity=7680                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14000
                                              iu=4
          variant="SED" ;;
      *"XP7680SEC0056"*)
          device_model="XP7680SEC0056"      ; product="Nytro 5360S"
          capacity=7680                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP3840SEC0076"*)
          device_model="XP3840SEC0076"      ; product="Nytro 5360S"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7000
                                              iu=4
          variant="ISE" ;;
      *"XP3840SEC0046"*)
          device_model="XP3840SEC0046"      ; product="Nytro 5360S"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7000
                                              iu=4
          variant="SED" ;;
      *"XP3840SEC0056"*)
          device_model="XP3840SEC0056"      ; product="Nytro 5360S"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7000
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XP1920SEC0076"*)
          device_model="XP1920SEC0076"      ; product="Nytro 5360S"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=3500
                                              iu=4
          variant="ISE" ;;
      *"XP1920SEC0046"*)
          device_model="XP1920SEC0046"      ; product="Nytro 5360S"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=3500
                                              iu=4
          variant="SED" ;;
      *"XP1920SEC0056"*)
          device_model="XP1920SEC0056"      ; product="Nytro 5360S"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=3500
                                              iu=4
          variant="FIPS 140-3" ;;
      *"XS15360SE70045"*)
          device_model="XS15360SE70045"     ; product="Nytro 3350"
          capacity=15360                    ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=1.0

          variant="Standard" ;;
      *"XS15360SE70055"*)
          device_model="XS15360SE70055"     ; product="Nytro 3350"
          capacity=15360                    ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=1.0

          variant="SED" ;;
      *"XS15360SE70065"*)
          device_model="XS15360SE70065"     ; product="Nytro 3350"
          capacity=15360                    ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=1.0

          variant="FIPS 140-2" ;;
      *"XS15360SE70075"*)
          device_model="XS15360SE70075"     ; product="Nytro 3350"
          capacity=15360                    ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=1.0

          variant="ISE" ;;
      *"XS7680SE70045"*)
          device_model="XS7680SE70045"      ; product="Nytro 3350"
          capacity=7680                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=1.0

          variant="Standard" ;;
      *"XS7680SE70055"*)
          device_model="XS7680SE70055"      ; product="Nytro 3350"
          capacity=7680                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=1.0

          variant="SED" ;;
      *"XS7680SE70065"*)
          device_model="XS7680SE70065"      ; product="Nytro 3350"
          capacity=7680                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=1.0

          variant="FIPS 140-2" ;;
      *"XS7680SE70075"*)
          device_model="XS7680SE70075"      ; product="Nytro 3350"
          capacity=7680                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=1.0

          variant="ISE" ;;
      *"XS3840SE70045"*)
          device_model="XS3840SE70045"      ; product="Nytro 3350"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=1.0

          variant="Standard" ;;
      *"XS3840SE70055"*)
          device_model="XS3840SE70055"      ; product="Nytro 3350"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=1.0

          variant="SED" ;;
      *"XS3840SE70065"*)
          device_model="XS3840SE70065"      ; product="Nytro 3350"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=1.0

          variant="FIPS 140-2" ;;
      *"XS3840SE70075"*)
          device_model="XS3840SE70075"      ; product="Nytro 3350"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=1.0

          variant="ISE" ;;
      *"XS1920SE70045"*)
          device_model="XS1920SE70045"      ; product="Nytro 3350"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=1.0

          variant="Standard" ;;
      *"XS1920SE70055"*)
          device_model="XS1920SE70055"      ; product="Nytro 3350"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=1.0

          variant="SED" ;;
      *"XS1920SE70065"*)
          device_model="XS1920SE70065"      ; product="Nytro 3350"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=1.0

          variant="FIPS 140-2" ;;
      *"XS1920SE70075"*)
          device_model="XS1920SE70075"      ; product="Nytro 3350"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=1.0

          variant="ISE" ;;
      *"XS960SE70045"*)
          device_model="XS960SE70045"       ; product="Nytro 3350"
          capacity=960                      ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=1.0

          variant="Standard" ;;
      *"XS960SE70055"*)
          device_model="XS960SE70055"       ; product="Nytro 3350"
          capacity=960                      ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=1.0

          variant="SED" ;;
      *"XS960SE70065"*)
          device_model="XS960SE70065"       ; product="Nytro 3350"
          capacity=960                      ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=1.0

          variant="FIPS 140-2" ;;
      *"XS960SE70075"*)
          device_model="XS960SE70075"       ; product="Nytro 3350"
          capacity=960                      ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=1.0

          variant="ISE" ;;
      *"XS6400LE70045"*)
          device_model="XS6400LE70045"      ; product="Nytro 3550"
          capacity=6400                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=3.0

          variant="Standard" ;;
      *"XS6400LE70055"*)
          device_model="XS6400LE70055"      ; product="Nytro 3550"
          capacity=6400                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=3.0

          variant="SED" ;;
      *"XS6400LE70065"*)
          device_model="XS6400LE70065"      ; product="Nytro 3550"
          capacity=6400                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=3.0

          variant="FIPS 140-2" ;;
      *"XS6400LE70075"*)
          device_model="XS6400LE70075"      ; product="Nytro 3550"
          capacity=6400                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=3.0

          variant="ISE" ;;
      *"XS3200LE70045"*)
          device_model="XS3200LE70045"      ; product="Nytro 3550"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=3.0

          variant="Standard" ;;
      *"XS3200LE70055"*)
          device_model="XS3200LE70055"      ; product="Nytro 3550"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=3.0

          variant="SED" ;;
      *"XS3200LE70065"*)
          device_model="XS3200LE70065"      ; product="Nytro 3550"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=3.0

          variant="FIPS 140-2" ;;
      *"XS3200LE70075"*)
          device_model="XS3200LE70075"      ; product="Nytro 3550"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=3.0

          variant="ISE" ;;
      *"XS1600LE70045"*)
          device_model="XS1600LE70045"      ; product="Nytro 3550"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=3.0

          variant="Standard" ;;
      *"XS1600LE70055"*)
          device_model="XS1600LE70055"      ; product="Nytro 3550"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=3.0

          variant="SED" ;;
      *"XS1600LE70065"*)
          device_model="XS1600LE70065"      ; product="Nytro 3550"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=3.0

          variant="FIPS 140-2" ;;
      *"XS1600LE70075"*)
          device_model="XS1600LE70075"      ; product="Nytro 3550"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=3.0

          variant="ISE" ;;
      *"XS800LE70045"*)
          device_model="XS800LE70045"       ; product="Nytro 3550"
          capacity=800                      ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=3.0

          variant="Standard" ;;
      *"XS800LE70055"*)
          device_model="XS800LE70055"       ; product="Nytro 3550"
          capacity=800                      ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=3.0

          variant="SED" ;;
      *"XS800LE70065"*)
          device_model="XS800LE70065"       ; product="Nytro 3550"
          capacity=800                      ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=3.0

          variant="FIPS 140-2" ;;
      *"XS800LE70075"*)
          device_model="XS800LE70075"       ; product="Nytro 3550"
          capacity=800                      ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=3.0

          variant="ISE" ;;
      *"XS3200ME70045"*)
          device_model="XS3200ME70045"      ; product="Nytro 3750"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=10.0

          variant="Standard" ;;
      *"XS3200ME70055"*)
          device_model="XS3200ME70055"      ; product="Nytro 3750"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=10.0

          variant="SED" ;;
      *"XS3200ME70065"*)
          device_model="XS3200ME70065"      ; product="Nytro 3750"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=10.0

          variant="FIPS 140-2" ;;
      *"XS3200ME70075"*)
          device_model="XS3200ME70075"      ; product="Nytro 3750"
          capacity=3200                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=10.0

          variant="ISE" ;;
      *"XS1600ME70045"*)
          device_model="XS1600ME70045"      ; product="Nytro 3750"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=10.0

          variant="Standard" ;;
      *"XS1600ME70055"*)
          device_model="XS1600ME70055"      ; product="Nytro 3750"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=10.0

          variant="SED" ;;
      *"XS1600ME70065"*)
          device_model="XS1600ME70065"      ; product="Nytro 3750"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=10.0

          variant="FIPS 140-2" ;;
      *"XS1600ME70075"*)
          device_model="XS1600ME70075"      ; product="Nytro 3750"
          capacity=1600                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=10.0

          variant="ISE" ;;
      *"XS800ME70045"*)
          device_model="XS800ME70045"       ; product="Nytro 3750"
          capacity=800                      ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=10.0

          variant="Standard" ;;
      *"XS800ME70055"*)
          device_model="XS800ME70055"       ; product="Nytro 3750"
          capacity=800                      ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=10.0

          variant="SED" ;;
      *"XS800ME70065"*)
          device_model="XS800ME70065"       ; product="Nytro 3750"
          capacity=800                      ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=10.0

          variant="FIPS 140-2" ;;
      *"XS800ME70075"*)
          device_model="XS800ME70075"       ; product="Nytro 3750"
          capacity=800                      ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=10.0

          variant="ISE" ;;
      *"XS400ME70045"*)
          device_model="XS400ME70045"       ; product="Nytro 3750"
          capacity=400                      ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=10.0

          variant="Standard" ;;
      *"XS400ME70055"*)
          device_model="XS400ME70055"       ; product="Nytro 3750"
          capacity=400                      ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=10.0

          variant="SED" ;;
      *"XS400ME70065"*)
          device_model="XS400ME70065"       ; product="Nytro 3750"
          capacity=400                      ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=10.0

          variant="FIPS 140-2" ;;
      *"XS400ME70075"*)
          device_model="XS400ME70075"       ; product="Nytro 3750"
          capacity=400                      ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sas"
          dwpd=10.0

          variant="ISE" ;;
      *"XA3840LE10063"*)
          device_model="XA3840LE10063"      ; product="Nytro 1351"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1

          variant="Standard" ;;
      *"XA3840LE10083"*)
          device_model="XA3840LE10083"      ; product="Nytro 1351"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1

          variant="SED TCG Enterprise" ;;
      *"XA1920LE10063"*)
          device_model="XA1920LE10063"      ; product="Nytro 1351"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1

          variant="Standard" ;;
      *"XA1920LE10083"*)
          device_model="XA1920LE10083"      ; product="Nytro 1351"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1

          variant="SED TCG Enterprise" ;;
      *"XA960LE10063"*)
          device_model="XA960LE10063"       ; product="Nytro 1351"
          capacity=960                      ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1

          variant="Standard" ;;
      *"XA960LE10083"*)
          device_model="XA960LE10083"       ; product="Nytro 1351"
          capacity=960                      ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1

          variant="SED TCG Enterprise" ;;
      *"XA480LE10063"*)
          device_model="XA480LE10063"       ; product="Nytro 1351"
          capacity=480                      ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1

          variant="Standard" ;;
      *"XA480LE10083"*)
          device_model="XA480LE10083"       ; product="Nytro 1351"
          capacity=480                      ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1

          variant="SED TCG Enterprise" ;;
      *"XA240LE10003"*)
          device_model="XA240LE10003"       ; product="Nytro 1351"
          capacity=240                      ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1

          variant="Standard" ;;
      *"XA240LE10023"*)
          device_model="XA240LE10023"       ; product="Nytro 1351"
          capacity=240                      ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1

          variant="SED TCG Enterprise" ;;
      *"XA3840ME10063"*)
          device_model="XA3840ME10063"      ; product="Nytro 1551"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=3

          variant="Standard" ;;
      *"XA3840ME10083"*)
          device_model="XA3840ME10083"      ; product="Nytro 1551"
          capacity=3840                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=3

          variant="SED TCG Enterprise" ;;
      *"XA1920ME10063"*)
          device_model="XA1920ME10063"      ; product="Nytro 1551"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=3

          variant="Standard" ;;
      *"XA1920ME10083"*)
          device_model="XA1920ME10083"      ; product="Nytro 1551"
          capacity=1920                     ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=3

          variant="SED TCG Enterprise" ;;
      *"XA960ME10063"*)
          device_model="XA960ME10063"       ; product="Nytro 1551"
          capacity=960                      ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=3

          variant="Standard" ;;
      *"XA960ME10083"*)
          device_model="XA960ME10083"       ; product="Nytro 1551"
          capacity=960                      ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=3

          variant="SED TCG Enterprise" ;;
      *"XA480ME10063"*)
          device_model="XA480ME10063"       ; product="Nytro 1551"
          capacity=480                      ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=3

          variant="Standard" ;;
      *"XA480ME10083"*)
          device_model="XA480ME10083"       ; product="Nytro 1551"
          capacity=480                      ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=3

          variant="SED TCG Enterprise" ;;
      *"XA240ME10003"*)
          device_model="XA240ME10003"       ; product="Nytro 1551"
          capacity=240                      ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=3

          variant="Standard" ;;
      *"XA240ME10023"*)
          device_model="XA240ME10023"       ; product="Nytro 1551"
          capacity=240                      ; vendor="Seagate"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=3

          variant="SED TCG Enterprise" ;;
      *"WUS4BB096D7P3E1"*)
          device_model="WUS4BB096D7P3E1"    ; product="Ultrastar DC SN640"
          capacity=960                      ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=0.8                          ; ratedendurance=1400

          variant="SE" ;;
      *"WUS4BB096D7P3E3"*)
          device_model="WUS4BB096D7P3E3"    ; product="Ultrastar DC SN640"
          capacity=960                      ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=0.8                          ; ratedendurance=1400

          variant="ISE" ;;
      *"WUS4BB096D7P3E4"*)
          device_model="WUS4BB096D7P3E4"    ; product="Ultrastar DC SN640"
          capacity=960                      ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=0.8                          ; ratedendurance=1400

          variant="TCG Ruby" ;;
      *"WUS4BB019D7P3E1"*)
          device_model="WUS4BB019D7P3E1"    ; product="Ultrastar DC SN640"
          capacity=1920                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=0.8                          ; ratedendurance=2800

          variant="SE" ;;
      *"WUS4BB019D7P3E3"*)
          device_model="WUS4BB019D7P3E3"    ; product="Ultrastar DC SN640"
          capacity=1920                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=0.8                          ; ratedendurance=2800

          variant="ISE" ;;
      *"WUS4BB019D7P3E4"*)
          device_model="WUS4BB019D7P3E4"    ; product="Ultrastar DC SN640"
          capacity=1920                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=0.8                          ; ratedendurance=2800

          variant="TCG Ruby" ;;
      *"WUS4BB038D7P3E1"*)
          device_model="WUS4BB038D7P3E1"    ; product="Ultrastar DC SN640"
          capacity=3840                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=0.8                          ; ratedendurance=5610

          variant="SE" ;;
      *"WUS4BB038D7P3E3"*)
          device_model="WUS4BB038D7P3E3"    ; product="Ultrastar DC SN640"
          capacity=3840                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=0.8                          ; ratedendurance=5610

          variant="ISE" ;;
      *"WUS4BB038D7P3E4"*)
          device_model="WUS4BB038D7P3E4"    ; product="Ultrastar DC SN640"
          capacity=3840                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=0.8                          ; ratedendurance=5610

          variant="TCG Ruby" ;;
      *"WUS4BB076D7P3E1"*)
          device_model="WUS4BB076D7P3E1"    ; product="Ultrastar DC SN640"
          capacity=7680                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=0.8                          ; ratedendurance=11210

          variant="SE" ;;
      *"WUS4BB076D7P3E3"*)
          device_model="WUS4BB076D7P3E3"    ; product="Ultrastar DC SN640"
          capacity=7680                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=0.8                          ; ratedendurance=11210

          variant="ISE" ;;
      *"WUS4BB076D7P3E4"*)
          device_model="WUS4BB076D7P3E4"    ; product="Ultrastar DC SN640"
          capacity=7680                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=0.8                          ; ratedendurance=11210

          variant="TCG Ruby" ;;
      *"WUS4CB080D7P3E3"*)
          device_model="WUS4CB080D7P3E3"    ; product="Ultrastar DC SN640"
          capacity=800                      ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=2                            ; ratedendurance=2920

          variant="ISE" ;;
      *"WUS4CB080D7P3E4"*)
          device_model="WUS4CB080D7P3E4"    ; product="Ultrastar DC SN640"
          capacity=800                      ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=2                            ; ratedendurance=2920

          variant="TCG Ruby" ;;
      *"WUS4CB016D7P3E3"*)
          device_model="WUS4CB016D7P3E3"    ; product="Ultrastar DC SN640"
          capacity=1600                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=2                            ; ratedendurance=5840

          variant="ISE" ;;
      *"WUS4CB016D7P3E4"*)
          device_model="WUS4CB016D7P3E4"    ; product="Ultrastar DC SN640"
          capacity=1600                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=2                            ; ratedendurance=5840

          variant="TCG Ruby" ;;
      *"WUS4CB032D7P3E3"*)
          device_model="WUS4CB032D7P3E3"    ; product="Ultrastar DC SN640"
          capacity=3200                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=2                            ; ratedendurance=11680

          variant="ISE" ;;
      *"WUS4CB032D7P3E4"*)
          device_model="WUS4CB032D7P3E4"    ; product="Ultrastar DC SN640"
          capacity=3200                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=2                            ; ratedendurance=11680

          variant="TCG Ruby" ;;
      *"WUS4CB064D7P3E3"*)
          device_model="WUS4CB064D7P3E3"    ; product="Ultrastar DC SN640"
          capacity=6400                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=2                            ; ratedendurance=23360

          variant="ISE" ;;
      *"WUS4CB064D7P3E4"*)
          device_model="WUS4CB064D7P3E4"    ; product="Ultrastar DC SN640"
          capacity=6400                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=2                            ; ratedendurance=23360

          variant="TCG Ruby" ;;
      *"WUS5EA176ESP5E1"*)
          device_model="WUS5EA176ESP5E1"    ; product="Ultrastar DC SN650"
          capacity=7680                     ; vendor="WD"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1

          variant="SE" ;;
      *"WUS5EA176ESP5E3"*)
          device_model="WUS5EA176ESP5E3"    ; product="Ultrastar DC SN650"
          capacity=7680                     ; vendor="WD"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1

          variant="ISE" ;;
      *"WUS5EA1A1ESP5E1"*)
          device_model="WUS5EA1A1ESP5E1"    ; product="Ultrastar DC SN650"
          capacity=15360                    ; vendor="WD"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1

          variant="SE" ;;
      *"WUS5EA1A1ESP5E3"*)
          device_model="WUS5EA1A1ESP5E3"    ; product="Ultrastar DC SN650"
          capacity=15360                    ; vendor="WD"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1

          variant="ISE" ;;
      *"WUS5EA138ESP7E1"*)
          device_model="WUS5EA138ESP7E1"    ; product="Ultrastar DC SN655"
          capacity=3840                     ; vendor="WD"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1

          variant="SE" ;;
      *"WUS5EA138ESP7E3"*)
          device_model="WUS5EA138ESP7E3"    ; product="Ultrastar DC SN655"
          capacity=3840                     ; vendor="WD"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1

          variant="ISE" ;;
      *"WUS5EA138ESP7E4"*)
          device_model="WUS5EA138ESP7E4"    ; product="Ultrastar DC SN655"
          capacity=3840                     ; vendor="WD"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1

          variant="TCG Ruby" ;;
      *"WUS5EA176ESP7E1"*)
          device_model="WUS5EA176ESP7E1"    ; product="Ultrastar DC SN655"
          capacity=7680                     ; vendor="WD"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1

          variant="SE" ;;
      *"WUS5EA176ESP7E3"*)
          device_model="WUS5EA176ESP7E3"    ; product="Ultrastar DC SN655"
          capacity=7680                     ; vendor="WD"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1

          variant="ISE" ;;
      *"WUS5EA176ESP7E4"*)
          device_model="WUS5EA176ESP7E4"    ; product="Ultrastar DC SN655"
          capacity=7680                     ; vendor="WD"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1

          variant="TCG Ruby" ;;
      *"WUS5EA1A1ESP7E1"*)
          device_model="WUS5EA1A1ESP7E1"    ; product="Ultrastar DC SN655"
          capacity=15360                    ; vendor="WD"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1

          variant="SE" ;;
      *"WUS5EA1A1ESP7E3"*)
          device_model="WUS5EA1A1ESP7E3"    ; product="Ultrastar DC SN655"
          capacity=15360                    ; vendor="WD"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1

          variant="ISE" ;;
      *"WUS5EA1A1ESP7E4"*)
          device_model="WUS5EA1A1ESP7E4"    ; product="Ultrastar DC SN655"
          capacity=15360                    ; vendor="WD"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1

          variant="TCG Ruby" ;;
      *"WUS5EC0B1ESP7Y1"*)
          device_model="WUS5EC0B1ESP7Y1"    ; product="Ultrastar DC SN655"
          capacity=30720                    ; vendor="WD"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1

          variant="SE" ;;
      *"WUS5EC0B1ESP7Y3"*)
          device_model="WUS5EC0B1ESP7Y3"    ; product="Ultrastar DC SN655"
          capacity=30720                    ; vendor="WD"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1

          variant="ISE" ;;
      *"WUS5EC0B1ESP7Y4"*)
          device_model="WUS5EC0B1ESP7Y4"    ; product="Ultrastar DC SN655"
          capacity=30720                    ; vendor="WD"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1

          variant="TCG Ruby" ;;
      *"WUS5EC0C1ESP7Y1"*)
          device_model="WUS5EC0C1ESP7Y1"    ; product="Ultrastar DC SN655"
          capacity=61440                    ; vendor="WD"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1

          variant="SE" ;;
      *"WUS5EC0C1ESP7Y3"*)
          device_model="WUS5EC0C1ESP7Y3"    ; product="Ultrastar DC SN655"
          capacity=61440                    ; vendor="WD"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1

          variant="ISE" ;;
      *"WUS5EC0C1ESP7Y4"*)
          device_model="WUS5EC0C1ESP7Y4"    ; product="Ultrastar DC SN655"
          capacity=61440                    ; vendor="WD"
          media="ssd"                       ; ff="u.3"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1

          variant="TCG Ruby" ;;
      *"WUS4BA119DSP3X1"*)
          device_model="WUS4BA119DSP3X1"    ; product="Ultrastar DC SN840"
          capacity=1920                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=1                            ; ratedendurance=3504

          variant="SE" ;;
      *"WUS4BA119DSP3X3"*)
          device_model="WUS4BA119DSP3X3"    ; product="Ultrastar DC SN840"
          capacity=1920                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=1                            ; ratedendurance=3504

          variant="ISE" ;;
      *"WUS4BA119DSP3X4"*)
          device_model="WUS4BA119DSP3X4"    ; product="Ultrastar DC SN840"
          capacity=1920                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=1                            ; ratedendurance=3504

          variant="TCG Ruby" ;;
      *"WUS4BA119DSP3X5"*)
          device_model="WUS4BA119DSP3X5"    ; product="Ultrastar DC SN840"
          capacity=1920                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=1                            ; ratedendurance=3504

          variant="TCG FIPS 140-2" ;;
      *"WUS4BA138DSP3X1"*)
          device_model="WUS4BA138DSP3X1"    ; product="Ultrastar DC SN840"
          capacity=3840                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=1                            ; ratedendurance=7008

          variant="SE" ;;
      *"WUS4BA138DSP3X3"*)
          device_model="WUS4BA138DSP3X3"    ; product="Ultrastar DC SN840"
          capacity=3840                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=1                            ; ratedendurance=7008

          variant="ISE" ;;
      *"WUS4BA138DSP3X4"*)
          device_model="WUS4BA138DSP3X4"    ; product="Ultrastar DC SN840"
          capacity=3840                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=1                            ; ratedendurance=7008

          variant="TCG Ruby" ;;
      *"WUS4BA138DSP3X5"*)
          device_model="WUS4BA138DSP3X5"    ; product="Ultrastar DC SN840"
          capacity=3840                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=1                            ; ratedendurance=7008

          variant="TCG FIPS 140-2" ;;
      *"WUS4BA176DSP3X1"*)
          device_model="WUS4BA176DSP3X1"    ; product="Ultrastar DC SN840"
          capacity=7680                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=1                            ; ratedendurance=14016

          variant="SE" ;;
      *"WUS4BA176DSP3X3"*)
          device_model="WUS4BA176DSP3X3"    ; product="Ultrastar DC SN840"
          capacity=7680                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=1                            ; ratedendurance=14016

          variant="ISE" ;;
      *"WUS4BA176DSP3X4"*)
          device_model="WUS4BA176DSP3X4"    ; product="Ultrastar DC SN840"
          capacity=7680                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=1                            ; ratedendurance=14016

          variant="TCG Ruby" ;;
      *"WUS4BA176DSP3X5"*)
          device_model="WUS4BA176DSP3X5"    ; product="Ultrastar DC SN840"
          capacity=7680                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=1                            ; ratedendurance=14016

          variant="TCG FIPS 140-2" ;;
      *"WUS4BA1A1DSP3X1"*)
          device_model="WUS4BA1A1DSP3X1"    ; product="Ultrastar DC SN840"
          capacity=15360                    ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=1                            ; ratedendurance=28032

          variant="SE" ;;
      *"WUS4BA1A1DSP3X3"*)
          device_model="WUS4BA1A1DSP3X3"    ; product="Ultrastar DC SN840"
          capacity=15360                    ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=1                            ; ratedendurance=28032

          variant="ISE" ;;
      *"WUS4BA1A1DSP3X4"*)
          device_model="WUS4BA1A1DSP3X4"    ; product="Ultrastar DC SN840"
          capacity=15360                    ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=1                            ; ratedendurance=28032

          variant="TCG Ruby" ;;
      *"WUS4BA1A1DSP3X5"*)
          device_model="WUS4BA1A1DSP3X5"    ; product="Ultrastar DC SN840"
          capacity=15360                    ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=1                            ; ratedendurance=28032

          variant="TCG FIPS 140-2" ;;
      *"WUS4C6416DSP3X1"*)
          device_model="WUS4C6416DSP3X1"    ; product="Ultrastar DC SN840"
          capacity=1600                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=3                            ; ratedendurance=8760

          variant="SE" ;;
      *"WUS4C6416DSP3X3"*)
          device_model="WUS4C6416DSP3X3"    ; product="Ultrastar DC SN840"
          capacity=1600                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=3                            ; ratedendurance=8760

          variant="ISE" ;;
      *"WUS4C6416DSP3X4"*)
          device_model="WUS4C6416DSP3X4"    ; product="Ultrastar DC SN840"
          capacity=1600                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=3                            ; ratedendurance=8760

          variant="TCG Ruby" ;;
      *"WUS4C6416DSP3X5"*)
          device_model="WUS4C6416DSP3X5"    ; product="Ultrastar DC SN840"
          capacity=1600                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=3                            ; ratedendurance=8760

          variant="TCG FIPS 140-2" ;;
      *"WUS4C6432DSP3X1"*)
          device_model="WUS4C6432DSP3X1"    ; product="Ultrastar DC SN840"
          capacity=3200                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=3                            ; ratedendurance=17520

          variant="SE" ;;
      *"WUS4C6432DSP3X3"*)
          device_model="WUS4C6432DSP3X3"    ; product="Ultrastar DC SN840"
          capacity=3200                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=3                            ; ratedendurance=17520

          variant="ISE" ;;
      *"WUS4C6432DSP3X4"*)
          device_model="WUS4C6432DSP3X4"    ; product="Ultrastar DC SN840"
          capacity=3200                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=3                            ; ratedendurance=17520

          variant="TCG Ruby" ;;
      *"WUS4C6432DSP3X5"*)
          device_model="WUS4C6432DSP3X5"    ; product="Ultrastar DC SN840"
          capacity=3200                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=3                            ; ratedendurance=17520

          variant="TCG FIPS 140-2" ;;
      *"WUS4C6464DSP3X1"*)
          device_model="WUS4C6464DSP3X1"    ; product="Ultrastar DC SN840"
          capacity=6400                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=3                            ; ratedendurance=35040

          variant="SE" ;;
      *"WUS4C6464DSP3X3"*)
          device_model="WUS4C6464DSP3X3"    ; product="Ultrastar DC SN840"
          capacity=6400                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=3                            ; ratedendurance=35040

          variant="ISE" ;;
      *"WUS4C6464DSP3X4"*)
          device_model="WUS4C6464DSP3X4"    ; product="Ultrastar DC SN840"
          capacity=6400                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=3                            ; ratedendurance=35040

          variant="TCG Ruby" ;;
      *"WUS4C6464DSP3X5"*)
          device_model="WUS4C6464DSP3X5"    ; product="Ultrastar DC SN840"
          capacity=6400                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=3                            ; ratedendurance=35040

          variant="TCG FIPS 140-2" ;;
      *"SDS6BA119PSP9X1"*)
          device_model="SDS6BA119PSP9X1"    ; product="SanDisk DC SN861"
          capacity=1920                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1

          variant="SE" ;;
      *"SDS6BA119PSP9X3"*)
          device_model="SDS6BA119PSP9X3"    ; product="SanDisk DC SN861"
          capacity=1920                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1

          variant="ISE" ;;
      *"SDS6BA119PSP9X7"*)
          device_model="SDS6BA119PSP9X7"    ; product="SanDisk DC SN861"
          capacity=1920                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1

          variant="TCG Opal 2.0" ;;
      *"SDS6BA138PSP9X1"*)
          device_model="SDS6BA138PSP9X1"    ; product="SanDisk DC SN861"
          capacity=3840                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1

          variant="SE" ;;
      *"SDS6BA138PSP9X3"*)
          device_model="SDS6BA138PSP9X3"    ; product="SanDisk DC SN861"
          capacity=3840                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1

          variant="ISE" ;;
      *"SDS6BA138PSP9X7"*)
          device_model="SDS6BA138PSP9X7"    ; product="SanDisk DC SN861"
          capacity=3840                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1

          variant="TCG Opal 2.0" ;;
      *"SDS6BA176PSP9X1"*)
          device_model="SDS6BA176PSP9X1"    ; product="SanDisk DC SN861"
          capacity=7680                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1

          variant="SE" ;;
      *"SDS6BA176PSP9X3"*)
          device_model="SDS6BA176PSP9X3"    ; product="SanDisk DC SN861"
          capacity=7680                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1

          variant="ISE" ;;
      *"SDS6BA176PSP9X7"*)
          device_model="SDS6BA176PSP9X7"    ; product="SanDisk DC SN861"
          capacity=7680                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1

          variant="TCG Opal 2.0" ;;
      *"SDS6CA216PSP9X1"*)
          device_model="SDS6CA216PSP9X1"    ; product="SanDisk DC SN861"
          capacity=1600                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3

          variant="SE" ;;
      *"SDS6CA216PSP9X3"*)
          device_model="SDS6CA216PSP9X3"    ; product="SanDisk DC SN861"
          capacity=1600                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3

          variant="ISE" ;;
      *"SDS6CA216PSP9X7"*)
          device_model="SDS6CA216PSP9X7"    ; product="SanDisk DC SN861"
          capacity=1600                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3

          variant="TCG Opal 2.0" ;;
      *"SDS6CA232PSP9X1"*)
          device_model="SDS6CA232PSP9X1"    ; product="SanDisk DC SN861"
          capacity=3200                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3

          variant="SE" ;;
      *"SDS6CA232PSP9X3"*)
          device_model="SDS6CA232PSP9X3"    ; product="SanDisk DC SN861"
          capacity=3200                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3

          variant="ISE" ;;
      *"SDS6CA232PSP9X7"*)
          device_model="SDS6CA232PSP9X7"    ; product="SanDisk DC SN861"
          capacity=3200                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3

          variant="TCG Opal 2.0" ;;
      *"SDS6CA264PSP9X1"*)
          device_model="SDS6CA264PSP9X1"    ; product="SanDisk DC SN861"
          capacity=6400                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3

          variant="SE" ;;
      *"SDS6CA264PSP9X3"*)
          device_model="SDS6CA264PSP9X3"    ; product="SanDisk DC SN861"
          capacity=6400                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3

          variant="ISE" ;;
      *"SDS6CA264PSP9X7"*)
          device_model="SDS6CA264PSP9X7"    ; product="SanDisk DC SN861"
          capacity=6400                     ; vendor="WD"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3

          variant="TCG Opal 2.0" ;;
      *"WUS6A7619PKP8X1"*)
          device_model="WUS6A7619PKP8X1"    ; product="Ultrastar DC SN861 (E1.S)"
          capacity=1920                     ; vendor="WD"
          media="ssd"                       ; ff="e1.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1

          variant="SE" ;;
      *"WUS6A7619PKP8X3"*)
          device_model="WUS6A7619PKP8X3"    ; product="Ultrastar DC SN861 (E1.S)"
          capacity=1920                     ; vendor="WD"
          media="ssd"                       ; ff="e1.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1

          variant="ISE" ;;
      *"WUS6A7619PKP8X7"*)
          device_model="WUS6A7619PKP8X7"    ; product="Ultrastar DC SN861 (E1.S)"
          capacity=1920                     ; vendor="WD"
          media="ssd"                       ; ff="e1.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1

          variant="TCG Opal 2.0" ;;
      *"WUS6A7638PKP8X1"*)
          device_model="WUS6A7638PKP8X1"    ; product="Ultrastar DC SN861 (E1.S)"
          capacity=3840                     ; vendor="WD"
          media="ssd"                       ; ff="e1.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1

          variant="SE" ;;
      *"WUS6A7638PKP8X3"*)
          device_model="WUS6A7638PKP8X3"    ; product="Ultrastar DC SN861 (E1.S)"
          capacity=3840                     ; vendor="WD"
          media="ssd"                       ; ff="e1.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1

          variant="ISE" ;;
      *"WUS6A7638PKP8X7"*)
          device_model="WUS6A7638PKP8X7"    ; product="Ultrastar DC SN861 (E1.S)"
          capacity=3840                     ; vendor="WD"
          media="ssd"                       ; ff="e1.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1

          variant="TCG Opal 2.0" ;;
      *"WUS6A7676PKP8X1"*)
          device_model="WUS6A7676PKP8X1"    ; product="Ultrastar DC SN861 (E1.S)"
          capacity=7680                     ; vendor="WD"
          media="ssd"                       ; ff="e1.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1

          variant="SE" ;;
      *"WUS6A7676PKP8X3"*)
          device_model="WUS6A7676PKP8X3"    ; product="Ultrastar DC SN861 (E1.S)"
          capacity=7680                     ; vendor="WD"
          media="ssd"                       ; ff="e1.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1

          variant="ISE" ;;
      *"WUS6A7676PKP8X7"*)
          device_model="WUS6A7676PKP8X7"    ; product="Ultrastar DC SN861 (E1.S)"
          capacity=7680                     ; vendor="WD"
          media="ssd"                       ; ff="e1.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1

          variant="TCG Opal 2.0" ;;
      *"SEDC600M/480G"*)
          device_model="SEDC600M/480G"      ; product="DC600M"
          capacity=480                      ; vendor="Kingston"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1                            ; ratedendurance=876 ;;
      *"SEDC600M/960G"*)
          device_model="SEDC600M/960G"      ; product="DC600M"
          capacity=960                      ; vendor="Kingston"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1                            ; ratedendurance=1752 ;;
      *"SEDC600M/1920G"*)
          device_model="SEDC600M/1920G"     ; product="DC600M"
          capacity=1920                     ; vendor="Kingston"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1                            ; ratedendurance=3504 ;;
      *"SEDC600M/3840G"*)
          device_model="SEDC600M/3840G"     ; product="DC600M"
          capacity=3840                     ; vendor="Kingston"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1                            ; ratedendurance=7008 ;;
      *"SEDC600M/7680G"*)
          device_model="SEDC600M/7680G"     ; product="DC600M"
          capacity=7680                     ; vendor="Kingston"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1                            ; ratedendurance=14016 ;;
      *"SEDC600ME/480G"*)
          device_model="SEDC600ME/480G"     ; product="DC600ME"
          capacity=480                      ; vendor="Kingston"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1                            ; ratedendurance=876

          variant="TCG Opal 2.0 / AES-256" ;;
      *"SEDC600ME/960G"*)
          device_model="SEDC600ME/960G"     ; product="DC600ME"
          capacity=960                      ; vendor="Kingston"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1                            ; ratedendurance=1752

          variant="TCG Opal 2.0 / AES-256" ;;
      *"SEDC600ME/1920G"*)
          device_model="SEDC600ME/1920G"    ; product="DC600ME"
          capacity=1920                     ; vendor="Kingston"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1                            ; ratedendurance=3504

          variant="TCG Opal 2.0 / AES-256" ;;
      *"SEDC600ME/3840G"*)
          device_model="SEDC600ME/3840G"    ; product="DC600ME"
          capacity=3840                     ; vendor="Kingston"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1                            ; ratedendurance=7008

          variant="TCG Opal 2.0 / AES-256" ;;
      *"SEDC600ME/7680G"*)
          device_model="SEDC600ME/7680G"    ; product="DC600ME"
          capacity=7680                     ; vendor="Kingston"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1                            ; ratedendurance=14016

          variant="TCG Opal 2.0 / AES-256" ;;
      *"SEDC500R/480G"*)
          device_model="SEDC500R/480G"      ; product="DC500R"
          capacity=480                      ; vendor="Kingston"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.5                          ; ratedendurance=438

          variant="SED AES-256" ;;
      *"SEDC500R/960G"*)
          device_model="SEDC500R/960G"      ; product="DC500R"
          capacity=960                      ; vendor="Kingston"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.5                          ; ratedendurance=876

          variant="SED AES-256" ;;
      *"SEDC500R/1920G"*)
          device_model="SEDC500R/1920G"     ; product="DC500R"
          capacity=1920                     ; vendor="Kingston"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.5                          ; ratedendurance=1752

          variant="SED AES-256" ;;
      *"SEDC500R/3840G"*)
          device_model="SEDC500R/3840G"     ; product="DC500R"
          capacity=3840                     ; vendor="Kingston"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.5                          ; ratedendurance=3504

          variant="SED AES-256" ;;
      *"SEDC500M/480G"*)
          device_model="SEDC500M/480G"      ; product="DC500M"
          capacity=480                      ; vendor="Kingston"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1.3                          ; ratedendurance=1139

          variant="SED AES-256" ;;
      *"SEDC500M/960G"*)
          device_model="SEDC500M/960G"      ; product="DC500M"
          capacity=960                      ; vendor="Kingston"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1.3                          ; ratedendurance=2278

          variant="SED AES-256" ;;
      *"SEDC500M/1920G"*)
          device_model="SEDC500M/1920G"     ; product="DC500M"
          capacity=1920                     ; vendor="Kingston"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1.3                          ; ratedendurance=4555

          variant="SED AES-256" ;;
      *"SEDC500M/3840G"*)
          device_model="SEDC500M/3840G"     ; product="DC500M"
          capacity=3840                     ; vendor="Kingston"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=1.3                          ; ratedendurance=9110

          variant="SED AES-256" ;;
      *"SEDC450R/480G"*)
          device_model="SEDC450R/480G"      ; product="DC450R"
          capacity=480                      ; vendor="Kingston"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.3                          ; ratedendurance=285

          variant="SED XTS-AES-256" ;;
      *"SEDC450R/960G"*)
          device_model="SEDC450R/960G"      ; product="DC450R"
          capacity=960                      ; vendor="Kingston"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.3                          ; ratedendurance=582

          variant="SED XTS-AES-256" ;;
      *"SEDC450R/1920G"*)
          device_model="SEDC450R/1920G"     ; product="DC450R"
          capacity=1920                     ; vendor="Kingston"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.3                          ; ratedendurance=1301

          variant="SED XTS-AES-256" ;;
      *"SEDC450R/7680G"*)
          device_model="SEDC450R/7680G"     ; product="DC450R"
          capacity=7680                     ; vendor="Kingston"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.3                          ; ratedendurance=5063

          variant="SED XTS-AES-256" ;;
      *"SEDC450R/3840G"*)
          device_model="SEDC450R/3840G"     ; product="DC450R"
          capacity=3840                     ; vendor="Kingston"
          media="ssd"                       ; ff="sff"
          interface="sata"
          dwpd=0.4                          ; ratedendurance=2823

          variant="SED XTS-AES-256" ;;
      *"SEDC1000BM8/240G"*)
          device_model="SEDC1000BM8/240G"   ; product="DC1000B"
          capacity=240                      ; vendor="Kingston"
          media="ssd"                       ; ff="m.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=0.5                          ; ratedendurance=248

          variant="SED AES-256" ;;
      *"SEDC1000BM8/480G"*)
          device_model="SEDC1000BM8/480G"   ; product="DC1000B"
          capacity=480                      ; vendor="Kingston"
          media="ssd"                       ; ff="m.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=0.5                          ; ratedendurance=475

          variant="SED AES-256" ;;
      *"SEDC2000BM8/240G"*)
          device_model="SEDC2000BM8/240G"   ; product="DC2000B"
          capacity=240                      ; vendor="Kingston"
          media="ssd"                       ; ff="m.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=0.4                          ; ratedendurance=175

          variant="heatsink" ;;
      *"SEDC2000BM8/480G"*)
          device_model="SEDC2000BM8/480G"   ; product="DC2000B"
          capacity=480                      ; vendor="Kingston"
          media="ssd"                       ; ff="m.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=0.4                          ; ratedendurance=350

          variant="heatsink" ;;
      *"SEDC2000BM8/960G"*)
          device_model="SEDC2000BM8/960G"   ; product="DC2000B"
          capacity=960                      ; vendor="Kingston"
          media="ssd"                       ; ff="m.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=0.4                          ; ratedendurance=700

          variant="heatsink" ;;
      *"SEDC2000BYM8/240G"*)
          device_model="SEDC2000BYM8/240G"  ; product="DC2000B"
          capacity=240                      ; vendor="Kingston"
          media="ssd"                       ; ff="m.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=0.4                          ; ratedendurance=175

          variant="non-heatsink" ;;
      *"SEDC1500M/960G"*)
          device_model="SEDC1500M/960G"     ; product="DC1500M"
          capacity=960                      ; vendor="Kingston"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=1 ;;
      *"SEDC1500M/1920G"*)
          device_model="SEDC1500M/1920G"    ; product="DC1500M"
          capacity=1920                     ; vendor="Kingston"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=1 ;;
      *"SEDC1500M/3840G"*)
          device_model="SEDC1500M/3840G"    ; product="DC1500M"
          capacity=3840                     ; vendor="Kingston"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=1 ;;
      *"SEDC1500M/7680G"*)
          device_model="SEDC1500M/7680G"    ; product="DC1500M"
          capacity=7680                     ; vendor="Kingston"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=3
          dwpd=1 ;;
      *"SEDC3000ME/3T8"*)
          device_model="SEDC3000ME/3T8"     ; product="DC3000ME"
          capacity=3840                     ; vendor="Kingston"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7008

          variant="TCG Opal 2.0 / AES-256" ;;
      *"SEDC3000ME/7T6"*)
          device_model="SEDC3000ME/7T6"     ; product="DC3000ME"
          capacity=7680                     ; vendor="Kingston"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14016

          variant="TCG Opal 2.0 / AES-256" ;;
      *"SEDC3000ME/15T3"*)
          device_model="SEDC3000ME/15T3"    ; product="DC3000ME"
          capacity=15360                    ; vendor="Kingston"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=28032

          variant="TCG Opal 2.0 / AES-256" ;;
      *"SEDC3000ME/30T7"*)
          device_model="SEDC3000ME/30T7"    ; product="DC3000ME"
          capacity=30720                    ; vendor="Kingston"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=56064

          variant="TCG Opal 2.0 / AES-256" ;;

      # ------------------------------------------------------------------------------
      # Kioxia CD9P/CD8P/CD8/CD7/CD6/CM9/CM7/CM6/XD8/XD7P/LC9 and Solidigm Gen5
      # D7-PS1010/PS1030 -- listed so that each is recognized.
      #
      # ENDURANCE IS DERIVED for every Kioxia row. Kioxia publishes DWPD only, no TBW,
      # in any product brief. These are capacity_TB x DWPD x 365 x 5 (5-year warranty).
      # Replace with a published figure if Kioxia ever prints one. Solidigm PS1010/1030
      # PBW figures ARE published, but the brief never states random vs sequential.
      #
      # PATTERN TRAPS: each is documented immediately above the entries it
      # applies to, rather than here, so it is read at the point of edit --
      # see CD9P, CD8P, KCMY-vs-KCM7, and LC9 below.
      # ------------------------------------------------------------------------------
      # TRAP: CD9P collapses -R and -V into ONE prefix. KCD9[XD]PUG* is CD9P-R at
      # 61T4/30T7/15T3/7T68/3T84/1T92 but CD9P-V at 12T8/6T40/3T20/1T60. The capacity
      # suffix is the only thing separating 1 DWPD from 3 DWPD -- keying on the prefix
      # alone is a 3x error in wear rate. Same applies to CD8P below.
      # The [XD] class is the variant axis: X=SIE, D=SED. Firmware is variant-specific.
      *KCD9[XD]PUG61T4*)
                                              product="CD9P-R"
          capacity=61440                    ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=112128 ;;
      *KCD9[XD]PUG30T7*)
                                              product="CD9P-R"
          capacity=30720                    ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=56064 ;;
      *KCD9[XD]PUG15T3*)
                                              product="CD9P-R"
          capacity=15360                    ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=28032 ;;
      *KCD9[XD]PUG7T68*)
                                              product="CD9P-R"
          capacity=7680                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14016 ;;
      *KCD9[XD]PUG3T84*)
                                              product="CD9P-R"
          capacity=3840                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7008 ;;
      *KCD9[XD]PUG1T92*)
                                              product="CD9P-R"
          capacity=1920                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=3504 ;;
      *KCD9[XD]PJE30T7*)
                                              product="CD9P-R"
          capacity=30720                    ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=56064 ;;
      *KCD9[XD]PJE15T3*)
                                              product="CD9P-R"
          capacity=15360                    ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=28032 ;;
      *KCD9[XD]PJE7T68*)
                                              product="CD9P-R"
          capacity=7680                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14016 ;;
      *KCD9[XD]PJE3T84*)
                                              product="CD9P-R"
          capacity=3840                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7008 ;;
      *KCD9[XD]PJE1T92*)
                                              product="CD9P-R"
          capacity=1920                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=3504 ;;
      *KCD9[XD]PUG12T8*)
                                              product="CD9P-V"
          capacity=12800                    ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=70080 ;;
      *KCD9[XD]PUG6T40*)
                                              product="CD9P-V"
          capacity=6400                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=35040 ;;
      *KCD9[XD]PUG3T20*)
                                              product="CD9P-V"
          capacity=3200                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=17520 ;;
      *KCD9[XD]PUG1T60*)
                                              product="CD9P-V"
          capacity=1600                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=8760 ;;
      *KCD9[XD]PJE12T8*)
                                              product="CD9P-V"
          capacity=12800                    ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=70080 ;;
      *KCD9[XD]PJE6T40*)
                                              product="CD9P-V"
          capacity=6400                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=35040 ;;
      *KCD9[XD]PJE3T20*)
                                              product="CD9P-V"
          capacity=3200                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=17520 ;;
      *KCD9[XD]PJE1T60*)
                                              product="CD9P-V"
          capacity=1600                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=8760 ;;
      # TRAP: CD8P collapses -R and -V into one prefix, exactly as CD9P above.
      # KCD8[1XD]PUG* is CD8P-R at 30T7/15T3/7T68/3T84/1T92 and CD8P-V at
      # 12T8/6T40/3T20/1T60. Match on the capacity suffix, never the prefix alone.
      # [1XD]: 1=base, X=SIE, D=SED.
      *KCD8[1XD]PUG30T7*)
                                              product="CD8P-R"
          capacity=30720                    ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=56064 ;;
      *KCD8[1XD]PUG15T3*)
                                              product="CD8P-R"
          capacity=15360                    ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=28032 ;;
      *KCD8[1XD]PUG7T68*)
                                              product="CD8P-R"
          capacity=7680                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14016 ;;
      *KCD8[1XD]PUG3T84*)
                                              product="CD8P-R"
          capacity=3840                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7008 ;;
      *KCD8[1XD]PUG1T92*)
                                              product="CD8P-R"
          capacity=1920                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=3504 ;;
      *KCD8[1XD]PJE15T3*)
                                              product="CD8P-R"
          capacity=15360                    ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=28032 ;;
      *KCD8[1XD]PJE7T68*)
                                              product="CD8P-R"
          capacity=7680                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14016 ;;
      *KCD8[1XD]PJE3T84*)
                                              product="CD8P-R"
          capacity=3840                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7008 ;;
      *KCD8[1XD]PJE1T92*)
                                              product="CD8P-R"
          capacity=1920                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=3504 ;;
      *KCD8[1XD]PUG12T8*)
                                              product="CD8P-V"
          capacity=12800                    ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=70080 ;;
      *KCD8[1XD]PUG6T40*)
                                              product="CD8P-V"
          capacity=6400                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=35040 ;;
      *KCD8[1XD]PUG3T20*)
                                              product="CD8P-V"
          capacity=3200                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=17520 ;;
      *KCD8[1XD]PUG1T60*)
                                              product="CD8P-V"
          capacity=1600                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=8760 ;;
      *KCD8[1XD]PJE12T8*)
                                              product="CD8P-V"
          capacity=12800                    ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=70080 ;;
      *KCD8[1XD]PJE6T40*)
                                              product="CD8P-V"
          capacity=6400                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=35040 ;;
      *KCD8[1XD]PJE3T20*)
                                              product="CD8P-V"
          capacity=3200                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=17520 ;;
      *KCD8[1XD]PJE1T60*)
                                              product="CD8P-V"
          capacity=1600                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=8760 ;;
      *KCD8[1XD]RUG15T3*)
                                              product="CD8-R"
          capacity=15360                    ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=28032 ;;
      *KCD8[1XD]RUG7T68*)
                                              product="CD8-R"
          capacity=7680                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=14016 ;;
      *KCD8[1XD]RUG3T84*)
                                              product="CD8-R"
          capacity=3840                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=7008 ;;
      *KCD8[1XD]RUG1T92*)
                                              product="CD8-R"
          capacity=1920                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=3504 ;;
      *KCD8[1XD]RUG960G*)
                                              product="CD8-R"
          capacity=960                      ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=1752 ;;
      *KCD8[1XD]VUG12T8*)
                                              product="CD8-V"
          capacity=12800                    ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=70080 ;;
      *KCD8[1XD]VUG6T40*)
                                              product="CD8-V"
          capacity=6400                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=35040 ;;
      *KCD8[1XD]VUG3T20*)
                                              product="CD8-V"
          capacity=3200                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=17520 ;;
      *KCD8[1XD]VUG1T60*)
                                              product="CD8-V"
          capacity=1600                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=8760 ;;
      *KCD8[1XD]VUG800G*)
                                              product="CD8-V"
          capacity=800                      ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=4380 ;;
      *KCD7[1X]RJE7T68*)
                                              product="CD7-R"
          capacity=7680                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14016 ;;
      *KCD7[1X]RJE3T84*)
                                              product="CD7-R"
          capacity=3840                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7008 ;;
      *KCD7[1X]RJE1T92*)
                                              product="CD7-R"
          capacity=1920                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=3504 ;;
      *KCD6[1XDF]LUL15T3*)
                                              product="CD6-R"
          capacity=15360                    ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=28032 ;;
      *KCD6[1XDF]LUL7T68*)
                                              product="CD6-R"
          capacity=7680                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=14016 ;;
      *KCD6[1XDF]LUL3T84*)
                                              product="CD6-R"
          capacity=3840                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=7008 ;;
      *KCD6[1XDF]LUL1T92*)
                                              product="CD6-R"
          capacity=1920                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=3504 ;;
      *KCD6[1XDF]LUL960G*)
                                              product="CD6-R"
          capacity=960                      ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=1                            ; ratedendurance=1752 ;;
      *KXDZ[1D]RJ97T68*)
                                              product="XD7P"
          capacity=7680                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e1.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14016 ;;
      *KXDZ[1D]RJ93T84*)
                                              product="XD7P"
          capacity=3840                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e1.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7008 ;;
      *KXDZ[1D]RJ91T92*)
                                              product="XD7P"
          capacity=1920                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e1.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=3504 ;;
      *KXDZ[1D]RJJ7T68*)
                                              product="XD7P"
          capacity=7680                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e1.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14016 ;;
      *KXDZ[1D]RJJ3T84*)
                                              product="XD7P"
          capacity=3840                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e1.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7008 ;;
      *KXDZ[1D]RJJ1T92*)
                                              product="XD7P"
          capacity=1920                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e1.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=3504 ;;
      *KXD8[1D]RJ97T68*)
                                              product="XD8"
          capacity=7680                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e1.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14016 ;;
      *KXD8[1D]RJ93T84*)
                                              product="XD8"
          capacity=3840                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e1.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7008 ;;
      *KXD8[1D]RJ91T92*)
                                              product="XD8"
          capacity=1920                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e1.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=3504 ;;
      *KXD8[1D]RJJ7T68*)
                                              product="XD8"
          capacity=7680                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e1.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14016 ;;
      *KXD8[1D]RJJ3T84*)
                                              product="XD8"
          capacity=3840                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e1.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7008 ;;
      *KXD8[1D]RJJ1T92*)
                                              product="XD8"
          capacity=1920                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e1.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=3504 ;;
      *KCM9[XDF]RUL61T4*)
                                              product="CM9-R"
          capacity=61440                    ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=112128 ;;
      *KCM9[XDF]RUL30T7*)
                                              product="CM9-R"
          capacity=30720                    ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=56064 ;;
      *KCM9[XDF]RUL15T3*)
                                              product="CM9-R"
          capacity=15360                    ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=28032 ;;
      *KCM9[XDF]RUL7T68*)
                                              product="CM9-R"
          capacity=7680                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14016 ;;
      *KCM9[XDF]RUL3T84*)
                                              product="CM9-R"
          capacity=3840                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7008 ;;
      *KCM9[XDF]RUL1T92*)
                                              product="CM9-R"
          capacity=1920                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=3504 ;;
      *KCM9[XDF]RJE30T7*)
                                              product="CM9-R"
          capacity=30720                    ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=56064 ;;
      *KCM9[XDF]RJE15T3*)
                                              product="CM9-R"
          capacity=15360                    ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=28032 ;;
      *KCM9[XDF]RJE7T68*)
                                              product="CM9-R"
          capacity=7680                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14016 ;;
      *KCM9[XDF]RJE3T84*)
                                              product="CM9-R"
          capacity=3840                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7008 ;;
      *KCM9[XDF]RJE1T92*)
                                              product="CM9-R"
          capacity=1920                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=3504 ;;
      *KCM9[XDF]VUL12T8*)
                                              product="CM9-V"
          capacity=12800                    ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=70080 ;;
      *KCM9[XDF]VUL6T40*)
                                              product="CM9-V"
          capacity=6400                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=35040 ;;
      *KCM9[XDF]VUL3T20*)
                                              product="CM9-V"
          capacity=3200                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=17520 ;;
      *KCM9[XDF]VUL1T60*)
                                              product="CM9-V"
          capacity=1600                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=8760 ;;
      *KCM9[XDF]VJE12T8*)
                                              product="CM9-V"
          capacity=12800                    ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=70080 ;;
      *KCM9[XDF]VJE6T40*)
                                              product="CM9-V"
          capacity=6400                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=35040 ;;
      *KCM9[XDF]VJE3T20*)
                                              product="CM9-V"
          capacity=3200                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=17520 ;;
      *KCM9[XDF]VJE1T60*)
                                              product="CM9-V"
          capacity=1600                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=8760 ;;
      # TRAP: the 2.5in Gen5 CM7 is KCMY..., NOT KCM7. KCM7... is the E3.S part only,
      # so a KCM7* glob silently misses every 2.5in CM7 while looking
      # entirely correct. Both spellings appear below on purpose.
      *KCMY[1XDF]RUG30T7*)
                                              product="CM7-R"
          capacity=30720                    ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=56064 ;;
      *KCMY[1XDF]RUG15T3*)
                                              product="CM7-R"
          capacity=15360                    ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=28032 ;;
      *KCMY[1XDF]RUG7T68*)
                                              product="CM7-R"
          capacity=7680                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14016 ;;
      *KCMY[1XDF]RUG3T84*)
                                              product="CM7-R"
          capacity=3840                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7008 ;;
      *KCMY[1XDF]RUG1T92*)
                                              product="CM7-R"
          capacity=1920                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=3504 ;;
      *KCM7[1XDF]RJE15T3*)
                                              product="CM7-R"
          capacity=15360                    ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=28032 ;;
      *KCM7[1XDF]RJE7T68*)
                                              product="CM7-R"
          capacity=7680                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14016 ;;
      *KCM7[1XDF]RJE3T84*)
                                              product="CM7-R"
          capacity=3840                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7008 ;;
      *KCM7[1XDF]RJE1T92*)
                                              product="CM7-R"
          capacity=1920                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=3504 ;;
      *KCMY[1XDF]VUG12T8*)
                                              product="CM7-V"
          capacity=12800                    ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=70080 ;;
      *KCMY[1XDF]VUG6T40*)
                                              product="CM7-V"
          capacity=6400                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=35040 ;;
      *KCMY[1XDF]VUG3T20*)
                                              product="CM7-V"
          capacity=3200                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=17520 ;;
      *KCMY[1XDF]VUG1T60*)
                                              product="CM7-V"
          capacity=1600                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=8760 ;;
      *KCM7[1XDF]VJE12T8*)
                                              product="CM7-V"
          capacity=12800                    ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=70080 ;;
      *KCM7[1XDF]VJE6T40*)
                                              product="CM7-V"
          capacity=6400                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=35040 ;;
      *KCM7[1XDF]VJE3T20*)
                                              product="CM7-V"
          capacity=3200                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=17520 ;;
      *KCM7[1XDF]VJE1T60*)
                                              product="CM7-V"
          capacity=1600                     ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=8760 ;;
      *KCM6[1XDF]VUL12T8*)
                                              product="CM6-V"
          capacity=12800                    ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=70080 ;;
      *KCM6[1XDF]VUL6T40*)
                                              product="CM6-V"
          capacity=6400                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=35040 ;;
      *KCM6[1XDF]VUL3T20*)
                                              product="CM6-V"
          capacity=3200                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=17520 ;;
      *KCM6[1XDF]VUL1T60*)
                                              product="CM6-V"
          capacity=1600                     ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=8760 ;;
      *KCM6[1XDF]VUL800G*)
                                              product="CM6-V"
          capacity=800                      ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=4
          dwpd=3                            ; ratedendurance=4380 ;;
      # TRAP: LC9 char 6 is the INDIRECTION UNIT -- Z=16KiB, D=4KiB -- and 30.72TB
      # ships in BOTH. RLC9[CEG]ZB30T7 and RLC9[CEG]DB30T7 are the same capacity with
      # different IUs, so they need different min_alloc_size AND carry different
      # endurance (0.3 vs 0.25 DWPD). This is the only line in any vendor catalog
      # where the IU is visible in the part number, and it is the clearest proof that
      # min_alloc_size cannot be inferred from capacity or family.
      # [CEG] is the variant axis here: C=SIE, E=SED, G=FIPS SED.
      *RLC9[CEG]ZB122T*)
                                              product="LC9"
          capacity=122880                   ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=0.3                          ; ratedendurance=67277
                                              iu=16 ;;
      *RLC9[CEG]ZB61T4*)
                                              product="LC9"
          capacity=61440                    ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=0.3                          ; ratedendurance=33638
                                              iu=16 ;;
      *RLC9[CEG]ZB30T7*)
                                              product="LC9"
          capacity=30720                    ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=0.3                          ; ratedendurance=16819
                                              iu=16 ;;
      *RLC9[CEG]DB30T7*)
                                              product="LC9"
          capacity=30720                    ; vendor="Kioxia"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=0.25                         ; ratedendurance=14016
                                              iu=4 ;;
      *RLC9[CEG]ZV245T*)
                                              product="LC9"
          capacity=245760                   ; vendor="Kioxia"
          media="ssd"                       ; ff="e3.l"
          interface="nvme"                  ; pcie_gen=5
          dwpd=0.3                          ; ratedendurance=134554
                                              iu=16 ;;
      *"SB5PHA7X019T"*)
          device_model="SB5PHA7X019T"       ; product="D7-PS1010"
          capacity=1920                     ; vendor="Solidigm"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=3500 ;;
      *"SB5PHA7X038T"*)
          device_model="SB5PHA7X038T"       ; product="D7-PS1010"
          capacity=3840                     ; vendor="Solidigm"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7000 ;;
      *"SB5PHA7X076T"*)
          device_model="SB5PHA7X076T"       ; product="D7-PS1010"
          capacity=7680                     ; vendor="Solidigm"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14000 ;;
      *"SB5PHA7X153T"*)
          device_model="SB5PHA7X153T"       ; product="D7-PS1010"
          capacity=15360                    ; vendor="Solidigm"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=28000 ;;
      *"SB5PH27X019T"*)
          device_model="SB5PH27X019T"       ; product="D7-PS1010"
          capacity=1920                     ; vendor="Solidigm"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=3500 ;;
      *"SB5PH27X038T"*)
          device_model="SB5PH27X038T"       ; product="D7-PS1010"
          capacity=3840                     ; vendor="Solidigm"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7000 ;;
      *"SB5PH27X076T"*)
          device_model="SB5PH27X076T"       ; product="D7-PS1010"
          capacity=7680                     ; vendor="Solidigm"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14000 ;;
      *"SB5PH27X153T"*)
          device_model="SB5PH27X153T"       ; product="D7-PS1010"
          capacity=15360                    ; vendor="Solidigm"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=28000 ;;
      *"SB5PHU7X038T"*)
          device_model="SB5PHU7X038T"       ; product="D7-PS1010"
          capacity=3840                     ; vendor="Solidigm"
          media="ssd"                       ; ff="e1.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7000 ;;
      *"SB5PHU7X076T"*)
          device_model="SB5PHU7X076T"       ; product="D7-PS1010"
          capacity=7680                     ; vendor="Solidigm"
          media="ssd"                       ; ff="e1.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14000 ;;
      *"SB5PHV7X038T"*)
          device_model="SB5PHV7X038T"       ; product="D7-PS1010"
          capacity=3840                     ; vendor="Solidigm"
          media="ssd"                       ; ff="e1.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=7000 ;;
      *"SB5PHV7X076T"*)
          device_model="SB5PHV7X076T"       ; product="D7-PS1010"
          capacity=7680                     ; vendor="Solidigm"
          media="ssd"                       ; ff="e1.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=1                            ; ratedendurance=14000 ;;
      *"SB5PHA7E016T"*)
          device_model="SB5PHA7E016T"       ; product="D7-PS1030"
          capacity=1600                     ; vendor="Solidigm"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=8700 ;;
      *"SB5PHA7E032T"*)
          device_model="SB5PHA7E032T"       ; product="D7-PS1030"
          capacity=3200                     ; vendor="Solidigm"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=17500 ;;
      *"SB5PHA7E064T"*)
          device_model="SB5PHA7E064T"       ; product="D7-PS1030"
          capacity=6400                     ; vendor="Solidigm"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=35000 ;;
      *"SB5PHA7E128T"*)
          device_model="SB5PHA7E128T"       ; product="D7-PS1030"
          capacity=12800                    ; vendor="Solidigm"
          media="ssd"                       ; ff="e3.s"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=70000 ;;
      *"SB5PH27E016T"*)
          device_model="SB5PH27E016T"       ; product="D7-PS1030"
          capacity=1600                     ; vendor="Solidigm"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=8700 ;;
      *"SB5PH27E032T"*)
          device_model="SB5PH27E032T"       ; product="D7-PS1030"
          capacity=3200                     ; vendor="Solidigm"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=17500 ;;
      *"SB5PH27E064T"*)
          device_model="SB5PH27E064T"       ; product="D7-PS1030"
          capacity=6400                     ; vendor="Solidigm"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=35000 ;;
      *"SB5PH27E128T"*)
          device_model="SB5PH27E128T"       ; product="D7-PS1030"
          capacity=12800                    ; vendor="Solidigm"
          media="ssd"                       ; ff="u.2"
          interface="nvme"                  ; pcie_gen=5
          dwpd=3                            ; ratedendurance=70000 ;;

      # Unmatched models land here and do nothing. Recognition is decided after the
      # case, by whether any arm set ${media}; see the note there.
      *)                                : ;;



  esac
  echo "device_info{disk=\"${disk}\",type=\"${disk_type}\",vendor=\"${vendor}\",product=\"${product}\",lun_id=\"${lun_id}\",model_family=\"${model_family}\",device_model=\"${device_model}\",serial_number=\"${serial_number}\",firmware_version=\"${fw_version}\",capacity=\"${capacity}\",media=\"${media}\",dwpd=\"${dwpd}\",rpm=\"${rpm}\",ff=\"${ff}\",interface=\"${interface}\",pcie_gen=\"${pcie_gen}\",variant=\"${variant}\",iu=\"${iu}\",ratedendurance=\"${ratedendurance}\"} 1"

  # Capacity as a SAMPLE VALUE, not just a label. ${capacity} is decimal GB from the SKU
  # table ("960", "16000"). It is already on device_info above, but a Prometheus label is
  # a string and PromQL has no label-to-number function -- so a capacity-scaled alert
  # threshold ("more than one grown defect per 2 TB") cannot be written against the label.
  # Emitting it as a value makes that expressible in one line. Guarded on a numeric
  # ${capacity}: unrecognized SKUs leave it empty, and an empty or non-numeric sample is
  # rejected by Prometheus rather than ingested as garbage.
  if [[ "${capacity}" =~ ^[0-9]+$ ]]; then
    echo "device_capacity_bytes{disk=\"${disk}\",type=\"${disk_type}\",device_model=\"${device_model}\",serial_number=\"${serial_number}\"} $(( capacity * 1000000000 ))"
  fi

  # Decide recognition once, here, rather than from inside the case. Every SKU arm sets
  # ${media} (self-test check 14), and nothing else does, so an empty ${media} means
  # no arm matched.
  [[ -z "${media}" ]] && sku_unrecognized=1

  # Extended log pages. Called from HERE, not from the main device loop, because ${ocp} is
  # set by the SKU case above and these locals never escape this function -- keeping the
  # probe next to the flag that authorizes it is the whole point. Both readers are
  # no-ops when their tool is missing or the gate says no, so this is safe on every host.
  # See the big block comment above read_nvme_log_pages for the page/field inventory.
  case "${disk_type}" in
    nvme)          read_nvme_log_pages "${disk}" "${disk_type}" "${serial_number}" "${ocp}" ;;
    scsi|sas)      read_sas_log_pages  "${disk}" "${disk_type}" "${serial_number}" ;;
  esac

  # 1 per device whose model matched no SKU entry. Alert on sum() > 0: the labels name
  # exactly what to add to the table. Deliberately per-device rather than a bare count
  # so the alert is actionable without going drive-hunting.
  if [[ "${sku_unrecognized}" == "1" ]]; then
    echo "device_sku_unrecognized{disk=\"${disk}\",type=\"${disk_type}\",vendor=\"${vendor}\",device_model=\"${device_model}\",model_family=\"${model_family}\",serial_number=\"${serial_number}\"} 1"
  fi

  # Rated endurance as its own gauge, in bytes, so PromQL can divide host writes by it
  # without having to parse a label. Emitted whenever the arm sets a non-zero
  # ratedendurance. Not every such figure is straight from a datasheet; see the
  # ratedendurance note at the top of parse_smartctl_info for how arms mark the rest.
  if [[ "${ratedendurance}" != "0" && -n "${ratedendurance}" ]]; then
    echo "device_rated_endurance_bytes{disk=\"${disk}\",type=\"${disk_type}\",serial_number=\"${serial_number}\",device_model=\"${device_model}\"} $(awk -v t="${ratedendurance}" 'BEGIN{printf "%.0f", t*1000*1000*1000*1000}')"
  fi

  # A recognized SSD with no rated endurance is a real gap -- it silently has no wear
  # alerting. Emitted so it can be alerted on separately from an unrecognized SKU.
  # SSD-only by design: no HDD vendor publishes a TBW figure at all. Verified across all
  # four Exos datasheets we hold (X16/X18/X20/X24) -- none carries TBW, DWPD, or even a
  # Workload Rate Limit row, only MTBF/AFR/NRRE. Checking HDDs would fire on every
  # spinner forever and drown the signal.
  if [[ "${media}" == "ssd" && ( "${ratedendurance}" == "0" || -z "${ratedendurance}" ) ]]; then
    echo "device_rated_endurance_missing{disk=\"${disk}\",type=\"${disk_type}\",vendor=\"${vendor}\",product=\"${product}\",device_model=\"${device_model}\",serial_number=\"${serial_number}\"} 1"
  fi
  echo "device_smart_healthy{disk=\"${disk}\",type=\"${disk_type}\"} ${smart_healthy}"

  # PCIe link state, NVMe only -- SAS/SATA devices sit behind an HBA and have
  # no per-drive PCIe link of their own.
  #
  # NF1 is excluded from collection, not merely from alerting. NF1 degrades its lane
  # width roughly ten times as often as U.2. That is a known property of an
  # edge-connector part on a riser, so the metric would only ever restate something
  # already understood.
  # Keyed on the SKU table's form factor rather than a model match, so a future NF1
  # SKU is covered without an edit here.
  # Coverage is gated on SKU RECOGNITION, not merely on the device being NVMe.
  # Both `interface` and `ff` are set only by a matching SKU case arm, so a drive
  # whose model matches no arm falls through with interface="" and gets no PCIe
  # sample at all. That is the right trade -- `ff` is what excludes NF1, and an
  # unmatched arm leaves no `ff` to test -- but the consequence is worth stating:
  # a degraded link on an unrecognized part goes unmonitored exactly while the
  # part is unrecognized. device_sku_unrecognized is the signal for that; adding
  # an arm restores link coverage along with everything else.
  if [[ "${interface}" == "nvme" && "${ff}" != "nf1" ]]; then
    emit_pcie_link_metrics "${disk}" "${disk_type}"
  fi
}

# A metric's emitter may declare its own HELP and TYPE with "# HELP <name> <text>" and
# "# TYPE <name> <type>" lines (no smartmon_ prefix; see declare_metric). Every other metric
# gets the generic pair. Strict parsers (exporter_exporter, promtool) reject a family whose
# HELP or TYPE appears twice, so each family must be contiguous: the C-locale sort keeps it
# that way and puts the "#" declarations ahead of every sample.
output_format_awk="$(
  cat <<'OUTPUTAWK'
BEGIN { v = "" }
/^# HELP / { split($0, w, " "); s = $0; sub(/^# HELP [^ ]+ /, "", s); help[w[3]] = s; next }
/^# TYPE / { split($0, w, " "); type[w[3]] = w[4]; next }
(v != $1 && $0 != $1 ){
  print "# HELP smartmon_" $1 " " (($1 in help) ? help[$1] : "SMART metric " $1);
  print "# TYPE smartmon_" $1 " " (($1 in type) ? type[$1] : "gauge");
  v = $1
}
($0 != $1 ) {print "smartmon_" $0}
OUTPUTAWK
)"

format_output() {
  LC_ALL=C sort |
    awk -F'{' "${output_format_awk}"
}

# uncorrected_read_errors: each SAS and SATA uncorrected-read counter copied under one name, so one query
# covers both; source says which counter. smartctl names SATA attribute 187 Reported_Uncorrect on HDDs and
# Uncorrectable_Error_Cnt on Samsung and Intel S4510 SSDs; both are copied, from ID 187 only, so a drivedb
# entry that gives either name to another ID can't feed this. Not covered: NVMe (media errors are noisy on
# some models).
add_uncorrected_read_errors() {
  declare_metric uncorrected_read_errors gauge "Uncorrected read errors, SAS or SATA; source says which counter."
  awk '
    function label(line, name) {
      if (!match(line, "[{,]" name "=\"[^\"]*\"")) return ""
      return substr(line, RSTART + length(name) + 3, RLENGTH - length(name) - 4)
    }
    { print }
    /^(scsi_read_uncorrected_errors|reported_uncorrect_raw|uncorrectable_error_cnt_raw)\{/ {
      src = "scsi_read_uncorrected"
      if (/^reported_uncorrect_raw/) src = "ata_reported_uncorrect"
      if (/^uncorrectable_error_cnt_raw/) src = "ata_uncorrectable_error_cnt"
      if (src ~ /^ata_/ && label($0, "smart_id") != "187") next
      printf "uncorrected_read_errors{disk=\"%s\",type=\"%s\",serial_number=\"%s\",source=\"%s\"} %s\n", \
             label($0, "disk"), label($0, "type"), label($0, "serial_number"), src, $NF
    }'
}

# declare_metric <name> <counter|gauge> <help text>: HELP and TYPE for format_output.
# The text must not contain a newline or a backslash.
declare_metric() {
  printf '# HELP %s %s\n# TYPE %s %s\n' "$1" "$3" "$1" "$2"
}

# =====================================================================================
# SELF-TEST  --  run with:  vsmartmon.sh --self-test
# =====================================================================================
# Every check here exists because the bug it catches actually shipped or nearly did.
# The SKU table is ~690 arms and the parse path has several places where a plausible
# edit silently produces wrong output rather than an error, so the failure mode this
# guards against is "looks fine, emits garbage".
#
# Runs against the script's own source ($0) plus the real parse functions -- never a
# re-implementation of the case statement, because a re-implementation is exactly what
# stops tracking the thing it claims to test.
#
# Exits 0 if all checks pass, 1 otherwise. Emits no metrics.
# =====================================================================================
self_test() {
  local src="${BASH_SOURCE[0]}" pass=0 fail=0 skip=0
  local case_body case_lines

  _ok()   { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
  _bad()  { fail=$((fail+1)); printf '  FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '         %s\n' "$2"; }
  # Neither a pass nor a failure: the host lacks the hardware to judge. Counted
  # separately so an environment that can check nothing cannot report all-clear.
  _skip() { skip=$((skip+1)); printf '  skip %s\n' "$1"; [ -n "${2:-}" ] && printf '         %s\n' "$2"; }
  _head() { printf '\n%s\n' "$1"; }

  case_body="$(awk '/^  case \$device_model in/,/^  esac/' "$src")"

  _head "SKU table structure"

  # 1. Quoting a bracket class disables globbing in a case pattern, which makes the
  #    arm unreachable. Re-quoting one is an easy, invisible regression.
  if printf '%s\n' "$case_body" | grep -qE '^\s+\*"[^"]*\[[A-Z0-9]+\][^"]*"\*?\)'; then
    _bad "no quoted bracket-class arm" "$(printf '%s\n' "$case_body" | grep -nE '^\s+\*"[^"]*\[[A-Z0-9]+\]' | head -3 | tr '\n' ' ')"
  else
    _ok "no quoted bracket-class arm (quoting would kill the glob)"
  fi

  # 2. A bracket arm that reassigns device_model writes the PATTERN LITERAL into the
  #    label, collapsing the X/D/F security-variant distinction.
  if printf '%s\n' "$case_body" | grep -A1 -E '^\s+\*[^"]*\[[A-Z0-9]+\][^"]*\*?\)' | grep -q 'device_model='; then
    _bad "bracket arms do not reassign device_model"
  else
    _ok "bracket arms leave device_model as reported"
  fi

  # 3. Duplicate patterns mean one arm is dead and edits to it do nothing.
  local dups
  dups="$(printf '%s\n' "$case_body" | grep -oE '^\s+\*"?[^)]*\)' | sed 's/^ *//' | sort | uniq -d | head -3)"
  if [ -n "$dups" ]; then _bad "no duplicate arm patterns" "$dups"; else _ok "no duplicate arm patterns"; fi

  # 4. A leading ';' is a bash syntax error. The fixed-slot renderer must pad an empty
  #    left column with spaces, never emit a separator with nothing before it.
  #
  #    KNOW WHAT THIS CHECK IS WORTH: it cannot fail. A leading ';' makes the whole file
  #    unparseable, so `--self-test' never runs to report it; `bash -n' names the line.
  #
  #    The protection comes from elsewhere: `bash <script> --self-test' exits non-zero
  #    on a parse error, so a pre-push hook or CI job that runs it blocks the change.
  #    Kept here because it documents the renderer's contract and would fire on a ';' in
  #    a non-executed region (a quoted heredoc, say). Do not read a green line here as
  #    evidence the table parses.
  if printf '%s\n' "$case_body" | grep -qE '^\s+;'; then
    _bad "no leading-semicolon lines"
  else
    _ok "no leading-semicolon lines"
  fi

  # 5. Fixed column slots: an attribute must land in the same place on every arm, so a
  #    missing attribute reads as absent rather than as a packing artifact.
  local slots_bad="" f
  for f in device_model product capacity vendor media ff interface pcie_gen \
           dwpd ratedendurance rpm iu variant ocp; do
    local cols
    # column offset of the attribute on every line it appears on; a padded right column
    # and a ';'-separated right column are the SAME column, so compare offsets, not shape
    # skip comment lines -- several explain an attribute in prose ("# iu=16 the P5336
    # is 16KB...") and would otherwise read as that attribute in a different column
    cols=$(printf '%s\n' "$case_body" | grep -v '^[[:space:]]*#' | grep -oE "^.*[^A-Za-z_]${f}=" \
           | awk -v k="${f}=" '{ print index($0,k) }' | sort -un | tr '\n' ',')
    case "$cols" in
      *,*,*) slots_bad="${slots_bad} ${f}(${cols%,})" ;;
    esac
  done
  if [ -n "$slots_bad" ]; then
    _bad "each attribute occupies one column slot" "offsets differ:${slots_bad}"
  else
    _ok "each attribute occupies one column slot"
  fi

  # 6. Width: the table stays readable only if it stays folded.
  local wide
  wide=$(printf '%s\n' "$case_body" | awk 'length>90' | wc -l | tr -d ' ')
  if [ "${wide:-0}" -gt 0 ]; then _bad "table stays inside 90 columns" "$wide line(s) over"; else _ok "table stays inside 90 columns"; fi

  _head "Parsing (against the real functions)"

  # 7. smartctl prints thousands separators. awk parses "22,922" as 22, which silently
  #    truncates NVMe power-on hours by a factor of ~1000, or 1,621 media errors to 1.
  local poh nvme_out cnt
  nvme_out=$(printf '%s\n' 'Power On Hours:                     22,922' \
                           'Controller Busy Time:               1,319' \
                           'Unsafe Shutdowns:                   1,042' \
                           'Power Cycles:                       2,113' \
                           'Error Information Log Entries:      3,005' \
                           'Media and Data Integrity Errors:    1,621' \
             | parse_smartctl_nvme_attributes /dev/nvme0n1 nvme TEST 2>/dev/null)
  poh=$(printf '%s\n' "$nvme_out" | awk '/power_on_hours/{print $NF}')
  if [ "${poh%%.*}" = "22922" ] || [ "$poh" = "22922" ]; then
    _ok "comma-separated values are not truncated (22,922 -> 22922)"
  else
    _bad "comma-separated values are not truncated" "got '$poh', want 22922"
  fi
  cnt=$(printf '%s\n' "$nvme_out" \
        | awk '/^(unsafe_shutdowns|power_cycles|error_information_log|media_and_data)/{printf "%s ", $NF}')
  if [ "$cnt" = "2113 1042 3005 1621 " ]; then
    _ok "comma-separated NVMe counters are not truncated (1,621 -> 1621)"
  else
    _bad "comma-separated NVMe counters are not truncated" "got '$cnt', want '2113 1042 3005 1621 '"
  fi

  # 8. The wear-polarity path rebuilds a 10-column row, so a wear attribute must come
  #    out as exactly one percentage_used sample, with no _value or _raw; only
  #    Wear_Leveling_Count also keeps its own row, for the P/E count in RAW.
  local praw want
  praw=$(printf '%s\n' \
         '202 Percent_Lifetime_Remain 0x0030   095   095   001    Old_age   Offline      -       5' \
         '177 Wear_Leveling_Count     0x0013   099   099   000    Pre-fail  Always       -       6' \
         | parse_smartctl_attributes /dev/sda sat TEST 2>/dev/null)
  want='percentage_used{disk="/dev/sda",type="sat",serial_number="TEST",smart_id="202"} 5
wear_leveling_count_value{disk="/dev/sda",type="sat",serial_number="TEST",smart_id="177"} 99
wear_leveling_count_raw{disk="/dev/sda",type="sat",serial_number="TEST",smart_id="177"} 6.000000e+00
percentage_used{disk="/dev/sda",type="sat",serial_number="TEST",smart_id="177"} 1'
  if [ "$praw" = "$want" ]; then
    _ok "a wear attribute arrives as percentage_used alone; Wear_Leveling_Count keeps its P/E count"
  else
    _bad "a wear attribute arrives as percentage_used alone; Wear_Leveling_Count keeps its P/E count" \
         "$(printf '%s' "$praw" | tr '\n' ' ')"
  fi

  # 9. Vendor labels must collapse to one spelling per vendor regardless of case or
  #    separators; two spellings mean a PromQL filter silently misses half the fleet.
  local vv bad_vendor=0 want
  for spec in "SEAGATE:Seagate" "Western Digital:WD" "WDC:WD" "SK hynix:Hynix" \
              "HYNIX:Hynix" "INTEL:Solidigm" "SOLIDIGM:Solidigm" "QEMU:QEMU"; do
    vendor="${spec%%:*}"; want="${spec##*:}"
    vv="$(echo "${vendor}" | tr 'A-Z' 'a-z' | tr -d ' _-')"
    case "${vv}" in
      seagate) vendor="Seagate" ;; toshiba) vendor="Toshiba" ;; kioxia) vendor="Kioxia" ;;
      micron) vendor="Micron" ;; samsung) vendor="Samsung" ;; solidigm|intel) vendor="Solidigm" ;;
      hgst|hitachi|hitachigst) vendor="HGST" ;; sandisk) vendor="SanDisk" ;;
      kingston) vendor="Kingston" ;; hynix|skhynix) vendor="Hynix" ;;
      wd|wdc|westerndigital) vendor="WD" ;;
    esac
    [ "$vendor" = "$want" ] || { bad_vendor=$((bad_vendor+1)); }
  done
  if [ "$bad_vendor" -eq 0 ]; then _ok "vendor aliases canonicalize (8 spellings)"; else _bad "vendor aliases canonicalize" "$bad_vendor wrong"; fi

  _head "OCP log page gating"

  # 10. POSIX awk has no hex literals: 0x20 evaluates to 0, which would make every OCP
  #     field read offset 0. gawk accepts it, so this passes by luck on EL and breaks
  #     anywhere else. Offsets must be decimal.
  if awk '/read_nvme_log_pages\(\)/,/^}/' "$src" | grep -qE '(le|hx)\(0x'; then
    _bad "OCP offsets are decimal, not hex"
  else
    _ok "OCP offsets are decimal (POSIX awk reads 0x20 as 0)"
  fi

  # 11. strtonum() is a gawk extension; the SAS path must not depend on it.
  if awk '/read_sas_log_pages\(\)/,/^}/' "$src" | grep -v '^[[:space:]]*#' | grep -q 'strtonum'; then
    _bad "SAS path avoids gawk-only strtonum()"
  else
    _ok "SAS path avoids gawk-only strtonum()"
  fi

  # 12. Tool detection must probe absolute paths: /usr/sbin is absent from a non-root
  #     PATH on EL7, so `command -v nvme` reports it missing on hosts that have it.
  if grep -q 'for c in /usr/sbin/nvme' "$src"; then
    _ok "nvme is found by absolute path, not PATH"
  else
    _bad "nvme is found by absolute path, not PATH"
  fi

  # 13. An all-zero GUID must be rejected. Several Intel/Solidigm parts return a full
  #     512-byte buffer with no GUID, which would otherwise publish as 19 zeroed
  #     metrics -- indistinguishable from a perfectly healthy drive.
  local guid_ok=0
  grep -q 'afd514c97c6f4f9ca4f2bfea2810afc5' "$src" && guid_ok=$((guid_ok+1))
  grep -q 'c5af1028eabff2a49c4f6f7cc914d5af' "$src" && guid_ok=$((guid_ok+1))
  if [ "$guid_ok" -eq 2 ]; then
    _ok "OCP GUID checked in both byte orders"
  else
    _bad "OCP GUID checked in both byte orders" "found $guid_ok of 2"
  fi

  _head "Coverage"

  # 14. Every arm must set media -- recognition is decided by an empty media after the
  #     case, so an arm that omits it makes a recognized drive look unrecognized.
  local nomedia
  nomedia=$(printf '%s\n' "$case_body" | awk '
    /^ +\*"?[^)]*\)/ { if (inarm && !seen) bad++; inarm=1; seen=0; next }
    /media=/ { seen=1 }
    /;;/ { if (inarm && !seen) bad++; inarm=0 }
    END { print bad+0 }')
  if [ "${nomedia:-0}" -eq 0 ]; then _ok "every arm sets media"; else _bad "every arm sets media" "$nomedia arm(s) do not"; fi

  _head "Known-model expectations"

  # 16. A corpus of REAL smartctl model strings with the product each must resolve to.
  #     A generic "is any arm shadowed" check cannot do this job: it derives a probe
  #     from each arm's own pattern, so the probe is the MINIMAL string satisfying it --
  #     e.g. "850 EVO  120GB" for *"850 EVO"*"120GB"*. Real strings are longer and carry
  #     the vendor prefix, and a short generic pattern latches onto exactly that prefix.
  #     The generic *"Samsung SSD 850"* arm matches "Samsung SSD 850 EVO 120GB" but NOT
  #     the minimal probe, so such a check passes while the arm is shadowed.
  #
  #     Concrete expectations catch it, and catch arm-ordering regressions generally.
  #     Strings here are as smartctl reports them.
  #
  #     SCOPE, STATED SO IT IS NOT MISREAD: this is a CORPUS test, not a structural one.
  #     It proves arm ordering only for the families enumerated below -- a few dozen
  #     of the ~690 arms. It says nothing about the rest. That is the correct trade
  #     for this kind of check, but do not read it as broader than it is.
  #     Add a line whenever a family's matching goes wrong; that is the cheapest
  #     possible regression test. It asserts `product` only, so an arm that matches
  #     correctly but has lost its `ratedendurance` passes here -- the runtime
  #     device_rated_endurance_missing metric is the backstop for that.
  local model_fails=0 model_total=0 spec want got
  for spec in \
      'Samsung SSD 850 EVO 120GB|850EVO'      'Samsung SSD 850 EVO 1TB|850EVO' \
      'Samsung SSD 850 EVO M.2 1TB|850EVO'    'Samsung SSD 850 PRO 2TB|850PRO' \
      'Samsung SSD 850 PRO 4TB|850PRO'        'Samsung SSD 860 EVO M.2 1TB|860EVO' \
      'Samsung SSD 860 EVO M.2 250GB|860EVO'  'SSD_860_EVO_M.2_250GB|860EVO' \
      'Samsung SSD 860 EVO 500GB|860EVO'      'Samsung SSD 860 PRO 1TB|860PRO' \
      'Samsung SSD 860 QVO 1TB|860' \
      'KCD9XPUG61T4|CD9P-R'                   'KCD9DPUG61T4|CD9P-R' \
      'KCD6XLUL15T3|CD6-R'                    'KCD61LUL15T3|CD6-R' \
      'KCM6XRUL15T3|CM6-R'                    'KCD8XPUG30T7|CD8P-R' \
      'KCD8DPUG30T7|CD8P-R' \
      'INTEL SSDPE2KX020T8|P4510'             'SOLIDIGM SBFPFABU153T|P5430' \
      'INTEL SSDPEWKX153T8|P4510'             \
      'SOLIDIGM SBFPF2BU307T|P5430'           'SAMSUNG MZQL215THBLA-00A07|PM9A3' \
      'SAMSUNG MZ1L2960HCJR-00A07|PM9A3'      'MTFDKCC30T7TGR|6500 ION' \
      'MTFDKCC7T6TGP-1BK1JABYY|7500 PRO'      'ST24000NM007H|ExosX24' \
      'ST16000NM007H|ExosX24'                 'ST20000NM002H-3KV133|ExosX24' \
      'Micron_5100_MTFDDAV960TCB|5100PRO'     'Micron_5100_MTFDDAK3T8TBY|5100ECO' \
      ; do
    model_total=$((model_total+1))
    want="${spec##*|}"
    got="$(printf 'Device Model:     %s\nSerial Number:    SELFTEST\n' "${spec%%|*}" \
           | parse_smartctl_info /dev/sda sat 2>/dev/null \
           | sed -n 's/.*product="\([^"]*\)".*/\1/p' | head -1)"
    if [ "$got" != "$want" ]; then
      model_fails=$((model_fails+1))
      [ "$model_fails" -le 4 ] && printf '         %-32s want=%-10s got=%s\n' "${spec%%|*}" "$want" "${got:-<none>}"
    fi
  done
  if [ "$model_fails" -eq 0 ]; then
    _ok "$model_total known model strings resolve to the expected product"
  else
    _bad "$model_total known model strings resolve to the expected product" "$model_fails wrong"
  fi

  _head "Endurance / DWPD consistency"

  # 15. dwpd, capacity and ratedendurance must agree. Backing the warranty term out of
  #     TBW/(capacity * dwpd) should land on 5 years for essentially the whole table,
  #     and on 10 for the 850 PRO family. A new arm that misses means one
  #     of the three numbers was mistyped, or a DWPD was derived against the wrong term
  #     (the trap: PRO-class parts carry a 10-year warranty, so using 5 halves the
  #     answer). SEVEN arms legitimately do not reconcile and are allowed below: in each
  #     the vendor publishes TBW and DWPD independently and the two disagree -- Kingston
  #     rounds DWPD down to 0.3/0.5, and Intel quotes 1.0 DWPD for the E1.L P4510 while
  #     its 22.7 PBW rating implies 0.81. Neither figure is ours to "correct".
  local endur
  endur=$(printf '%s\n' "$case_body" | grep -v '^[[:space:]]*#' | awk '
    /^ +\*/ { pat=$0; cap=0; dwpd=0; tbw=0 }
    { if (match($0, /capacity=[0-9]+/))       { v=substr($0,RSTART+9,RLENGTH-9); cap=v+0 }
      if (match($0, /dwpd=[0-9.]+/))          { v=substr($0,RSTART+5,RLENGTH-5); dwpd=v+0 }
      if (match($0, /ratedendurance=[0-9]+/)) { v=substr($0,RSTART+15,RLENGTH-15); tbw=v+0 } }
    /;;/ {
      if (cap>0 && dwpd>0 && tbw>0) {
        yrs = tbw/((cap/1000.0)*dwpd)/365.0
        # Accept 5yr OR 10yr -- both are real terms in this table (EVO 5, PRO 10), and
        # using the wrong one is the actual trap. Tolerance is +/-8% because dwpd is
        # stored to 2 decimals, and rounding 0.0856 to 0.09 is already 5% off; a
        # mistyped capacity or a 10x TBW error lands far outside this.
        if ((yrs < 4.6 || yrs > 5.4) && (yrs < 9.2 || yrs > 10.8)) {
          # Whitelist the EXACT capacities audited, not the family -- excluding all of
          # SEDC450R would silently skip a future DC450R capacity with a mistyped figure.
          if (pat !~ /SEDC450R\/(480|960|1920|7680)G/ &&
              pat !~ /SEDC1000BM8\/(240|480)G/ &&
              pat !~ /SSDPEWKX153T8/) {
            gsub(/^ +/,"",pat); printf "%s(%.2fyr) ", pat, yrs
          }
        }
      }
      cap=0; dwpd=0; tbw=0
    }')
  if [ -z "$endur" ]; then
    _ok "dwpd/capacity/ratedendurance reconcile on a 5-year term"
  else
    _bad "dwpd/capacity/ratedendurance reconcile on a 5-year term" "$endur"
  fi

  _head "PCIe link metrics"

  # 17. Under nvme_core.multipath=Y a namespace's ->device is a virtual
  #     nvme-subsystem with no PCI attributes, so /sys/block/<ns>/device/device
  #     dead-ends and every link value reads empty, while looking like it worked.
  #     The link belongs to the controller, so read it there.
  local pcie_fn
  pcie_fn=$(declare -f emit_pcie_link_metrics 2>/dev/null)
  # Match the line that RESOLVES the PCI device, not the [ -d ] existence guard
  # above it -- a bare /sys/class/nvme/ grep passes against the multipath bug,
  # because the guard still mentions that path while the readlink is wrong.
  if printf '%s' "$pcie_fn" |
       grep -qE 'readlink[^|]*"?/sys/class/nvme/\$\{?ctl\}?/device'; then
    _ok "PCIe link read from the controller, not the namespace"
  else
    _bad "PCIe link read from the controller, not the namespace" \
         "PCI device not resolved via /sys/class/nvme/<ctl>/device"
  fi

  # And prove it against real sysfs where there is any: source greps only check
  # that the code says the right thing, not that the kernel agrees.
  local _ctl _ns
  _ctl=$(find /sys/class/nvme -mindepth 1 -maxdepth 1 -name 'nvme[0-9]*' \
           -printf '%f\n' 2>/dev/null | head -1)
  if [ -n "${_ctl}" ]; then
    _ns=$(find "/sys/block" -mindepth 1 -maxdepth 1 -name "${_ctl}n[0-9]*" \
            -printf '%f\n' 2>/dev/null | head -1)
    if [ -n "${_ns}" ] &&
       emit_pcie_link_metrics "/dev/${_ns}" nvme 2>/dev/null |
         grep -q '^device_pcie_link_speed_gts{'; then
      _ok "emits PCIe samples for a real controller (${_ctl})"
    else
      _bad "emits PCIe samples for a real controller (${_ctl})" "no samples emitted"
    fi
  else
    _skip "emits PCIe samples for a real controller" "no NVMe controller here"
  fi
  if printf '%s' "$pcie_fn" | grep -qE '/sys/block/[^ ]*device/device'; then
    _bad "namespace ->device/device path not used" "multipath-unsafe path present"
  else
    _ok "namespace ->device/device path not used"
  fi

  # 18/19. Driven against a synthetic sysfs rather than grepped for. Greps were
  #        worthless here: a check for 'max_link_speed' and '${up}' passed against
  #        BOTH a version that dropped the slot cap out of the min() and one that
  #        never read the upstream port, because the vocabulary outlives the bug.
  #
  #        The tree models the case that matters -- a gen5 x4 drive in a gen3 slot,
  #        negotiated x1. Drive cap 32.0 GT/s x4, slot cap 8.0 GT/s x4. Expected
  #        speed must come out 8.0 (the slot), NOT 32.0 (the drive): comparing
  #        against the drive cap alone produces false positives on every M.2 boot
  #        device and every newer-generation drive in an older slot.
  local fake pcidev updev out
  fake=$(mktemp -d 2>/dev/null)
  if [ -n "${fake}" ] && [ -d "${fake}" ]; then
    updev="${fake}/sys/devices/pci0000:00/0000:00:1d.0"
    pcidev="${updev}/0000:5e:00.0"
    mkdir -p "${pcidev}" "${fake}/sys/class/nvme/nvme0"
    ln -s "${pcidev}" "${fake}/sys/class/nvme/nvme0/device"
    printf '32.0 GT/s PCIe\n' > "${pcidev}/current_link_speed"
    printf '32.0 GT/s PCIe\n' > "${pcidev}/max_link_speed"
    printf '1\n'              > "${pcidev}/current_link_width"
    printf '4\n'              > "${pcidev}/max_link_width"
    printf '8.0 GT/s PCIe\n'  > "${updev}/max_link_speed"
    printf '4\n'              > "${updev}/max_link_width"

    out=$(VSMARTMON_SYSFS_ROOT="${fake}" \
            emit_pcie_link_metrics /dev/nvme0n1 nvme 2>/dev/null)

    _want() {
      local metric="$1" want="$2" got
      got=$(printf '%s\n' "$out" | sed -n "s/^${metric}{[^}]*} //p")
      if [ "${got}" = "${want}" ]; then
        _ok "${metric} = ${want}"
      else
        _bad "${metric} = ${want}" "got '${got}'"
      fi
    }
    _want device_pcie_link_speed_expected_gts 8.0
    _want device_pcie_slot_speed_cap_gts 8.0
    _want device_pcie_link_speed_cap_gts 32.0
    _want device_pcie_link_width_expected 4
    _want device_pcie_link_width 1

    # the degraded condition the alert keys on must be visible in this sample
    local n_s n_e
    n_s=$(printf '%s\n' "$out" | sed -n 's/^device_pcie_link_width{[^}]*} //p')
    n_e=$(printf '%s\n' "$out" | sed -n 's/^device_pcie_link_width_expected{[^}]*} //p')
    if [ -n "${n_s}" ] && [ -n "${n_e}" ] && [ "${n_s}" -lt "${n_e}" ]; then
      _ok "alert condition fires on a genuinely narrowed link"
    else
      _bad "alert condition fires on a genuinely narrowed link" "width ${n_s} vs expected ${n_e}"
    fi

    # Fixture B -- the M.2 boot pair, and the reason no boot-drive exclusion list
    # exists. The stick is a x4 part seated in a x2 socket and negotiates 8.0 GT/s
    # x2; the upstream port advertises exactly 8.0 GT/s x2. So expected == negotiated
    # and it stays silent on its own, on every such boot device, with nothing to
    # keep in a list. Note cap_w=4 but slot_w=2: fixture A has both at 4, which makes
    # min(cap,slot) indistinguishable from cap alone -- dropping the slot cap out of
    # the WIDTH min() passed fixture A cleanly.
    printf '8.0 GT/s PCIe\n' > "${pcidev}/current_link_speed"
    printf '8.0 GT/s PCIe\n' > "${pcidev}/max_link_speed"
    printf '2\n'             > "${pcidev}/current_link_width"
    printf '4\n'             > "${pcidev}/max_link_width"
    printf '8.0 GT/s PCIe\n' > "${updev}/max_link_speed"
    printf '2\n'             > "${updev}/max_link_width"
    out=$(VSMARTMON_SYSFS_ROOT="${fake}" \
            emit_pcie_link_metrics /dev/nvme0n1 nvme 2>/dev/null)
    _want device_pcie_link_width_expected 2
    _want device_pcie_link_width 2
    _want device_pcie_link_speed_expected_gts 8.0

    n_s=$(printf '%s\n' "$out" | sed -n 's/^device_pcie_link_width{[^}]*} //p')
    n_e=$(printf '%s\n' "$out" | sed -n 's/^device_pcie_link_width_expected{[^}]*} //p')
    if [ -n "${n_s}" ] && [ -n "${n_e}" ] && [ "${n_s}" -ge "${n_e}" ]; then
      _ok "an M.2 boot drive does not fire (x2 in a x2 socket)"
    else
      _bad "an M.2 boot drive does not fire (x2 in a x2 socket)" \
           "width ${n_s} vs expected ${n_e} -- would page on every boot device"
    fi

    # Fixture D -- every PCIe generation, present and future, in one loop.
    # Nothing in this code maps GT/s onto a generation number: caps are compared
    # as plain decimals, so a new rate works the day the kernel adds it to
    # pci_speed_string(). A gen-number lookup table would have needed an edit per
    # generation and would mis-handle anything it had not been taught yet.
    #
    # The sequence is the PCIe doubling: 2.5, 5, 8 (the one irregular step, 8b/10b
    # giving way to 128b/130b), then 16, 32, 64, 128 and onward. 256 is where
    # PCI-SIG has said gen8 is headed; 512 is not specified by anything and is
    # here precisely to show that an unspecified future rate needs no edit either.
    #
    # CXL is deliberately absent: it shares these electricals and reports the same
    # GT/s strings, but this collector enumerates /sys/class/nvme, so a CXL memory
    # expander is never reached. Monitoring a CXL link means a separate collector over
    # /sys/bus/cxl, where the same min(device, slot) shape would apply.
    local gen_fail=0 gen_desc="" rate lower
    lower=""
    for rate in 2.5 5.0 8.0 16.0 32.0 64.0 128.0 256.0 512.0; do
      printf '%s GT/s PCIe\n' "${rate}" > "${pcidev}/max_link_speed"
      printf '%s GT/s PCIe\n' "${rate}" > "${pcidev}/current_link_speed"
      printf '%s GT/s PCIe\n' "${rate}" > "${updev}/max_link_speed"
      printf '4\n' > "${pcidev}/current_link_width"
      printf '4\n' > "${pcidev}/max_link_width"
      printf '4\n' > "${updev}/max_link_width"
      out=$(VSMARTMON_SYSFS_ROOT="${fake}" \
              emit_pcie_link_metrics /dev/nvme0n1 nvme 2>/dev/null)
      got=$(printf '%s\n' "$out" |
              sed -n 's/^device_pcie_link_speed_expected_gts{[^}]*} //p')
      if [ "${got}" != "${rate}" ]; then
        gen_fail=$((gen_fail+1)); gen_desc="${gen_desc} ${rate}->${got:-nothing}"
        lower="${rate}"; continue
      fi
      # and the same rate, negotiated one generation down, must fire
      if [ -n "${lower}" ]; then
        printf '%s GT/s PCIe\n' "${lower}" > "${pcidev}/current_link_speed"
        out=$(VSMARTMON_SYSFS_ROOT="${fake}" \
                emit_pcie_link_metrics /dev/nvme0n1 nvme 2>/dev/null)
        g_s=$(printf '%s\n' "$out" | sed -n 's/^device_pcie_link_speed_gts{[^}]*} //p')
        g_e=$(printf '%s\n' "$out" |
                sed -n 's/^device_pcie_link_speed_expected_gts{[^}]*} //p')
        if ! awk -v a="${g_s}" -v b="${g_e}" 'BEGIN{exit !(a<b)}'; then
          gen_fail=$((gen_fail+1)); gen_desc="${gen_desc} ${lower}in${rate}-silent"
        fi
      fi
      lower="${rate}"
    done
    if [ "${gen_fail}" -eq 0 ]; then
      _ok "every PCIe rate 2.5 to 512 GT/s parses, compares and alerts"
    else
      _bad "every PCIe rate 2.5 to 512 GT/s parses, compares and alerts" \
           "${gen_fail} failures:${gen_desc}"
    fi

    # Fixture C -- a drive being pulled, in the kernel's three ways of saying
    # "link down". All three must be silent, and the middle one is the reason
    # this is tested rather than assumed: an untrained link commonly reports a
    # numeric 2.5 GT/s with width 0, which sails through the numeric guard and
    # would fire as "x0 of x4" without the width>0 check. Paging on that
    # would mean paging on every drive pulled without a clean BMC eject.
    local dead_fires=0 dead_desc=""
    _dead() {
      printf '%s\n' "$1" > "${pcidev}/current_link_speed"
      printf '%s\n' "$2" > "${pcidev}/current_link_width"
      printf '32.0 GT/s PCIe\n' > "${pcidev}/max_link_speed"
      printf '4\n'              > "${pcidev}/max_link_width"
      printf '8.0 GT/s PCIe\n'  > "${updev}/max_link_speed"
      printf '4\n'              > "${updev}/max_link_width"
      local o
      o=$(VSMARTMON_SYSFS_ROOT="${fake}" \
            emit_pcie_link_metrics /dev/nvme0n1 nvme 2>/dev/null)
      if [ -n "${o}" ]; then
        dead_fires=$((dead_fires+1)); dead_desc="${dead_desc} [$1 x$2]"
      fi
    }
    _dead Unknown 0
    _dead Unknown 4
    _dead "2.5 GT/s PCIe" 0
    _dead "8.0 GT/s PCIe" 0
    if [ "${dead_fires}" -eq 0 ]; then
      _ok "an untrained link stays silent (offline drive is an OSD alert)"
    else
      _bad "an untrained link stays silent (offline drive is an OSD alert)" \
           "${dead_fires} of 4 down-states emitted:${dead_desc}"
    fi

    # A clean BMC eject removes the controller outright, so there is nothing to
    # enumerate and the series simply goes stale. Never a page for planned work.
    rm -f "${fake}/sys/class/nvme/nvme0/device"
    if [ -z "$(VSMARTMON_SYSFS_ROOT="${fake}" \
                 emit_pcie_link_metrics /dev/nvme0n1 nvme 2>/dev/null)" ]; then
      _ok "an ejected or not-yet-enumerated slot emits nothing"
    else
      _bad "an ejected or not-yet-enumerated slot emits nothing" "samples emitted"
    fi
    ln -s "${pcidev}" "${fake}/sys/class/nvme/nvme0/device"

    # A partial sysfs read must emit NOTHING. Half a metric set reads as a
    # degraded link and pages someone for a collector bug.
    rm -f "${updev}/max_link_width"
    out=$(VSMARTMON_SYSFS_ROOT="${fake}" \
            emit_pcie_link_metrics /dev/nvme0n1 nvme 2>/dev/null)
    if [ -z "${out}" ]; then
      _ok "partial reads emit nothing"
    else
      _bad "partial reads emit nothing" \
           "$(printf '%s\n' "$out" | grep -c .) samples emitted with a missing attribute"
    fi
    rm -rf "${fake}"
  else
    _skip "expected link derived from both drive and slot caps" "no writable tmpdir"
    _skip "partial reads emit nothing" "no writable tmpdir"
  fi

  # 20. NF1 is excluded from collection, keyed on the SKU table's form factor
  #     rather than a model string so a future NF1 part needs no edit here. It
  #     degrades lane width roughly ten times as often as U.2 -- known,
  #     so the metric would only restate it.
  # Inspect the CALLER's body, not $0. Grepping the whole script for a pattern
  # loose enough to describe the guard also matches this check's own source, so it
  # could never fail, even with the guard deleted.
  local caller_fn
  caller_fn=$(declare -f parse_smartctl_info 2>/dev/null)
  if printf '%s' "$caller_fn" | grep -q 'emit_pcie_link_metrics' &&
     printf '%s' "$caller_fn" | grep -qE 'ff[^=]*!=[^=]*nf1'; then
    _ok "NF1 excluded from PCIe collection by form factor"
  else
    _bad "NF1 excluded from PCIe collection by form factor" "no ff=nf1 guard at the call site"
  fi

  _head "SAS port log page 0x18"

  # 21. Through the real read_sas_log_pages, with sg_logs replaced by a function that
  #     prints a captured ST16000NM002G page (sg3_utils 1.47; 1.44 prints the same rows;
  #     1.37 is check 22) for -p 0x18 and fails every other page. The phy event descriptors carry
  #     different numbers than the "=" rows, so reading the wrong row shows up as a wrong
  #     value, and port 2 has nothing attached but nonzero counters, so it must not emit.
  _fake_sg_logs() {
    [ "$2" = 0x18 ] || return 1
    cat <<'PAGE'
    SEAGATE   ST16000NM002G     E003
Protocol Specific port page for SAS SSP  (sas-2) [0x18]
relative target port id = 1
  generation code = 0
  number of phys = 1
  phy identifier = 0
    attached SAS device type: expander device
    attached reason: SMP phy control function
    reason: unknown
    negotiated logical link rate: 12 Gbps
    attached initiator port: ssp=0 stp=0 smp=0
    attached target port: ssp=0 stp=0 smp=1
    SAS address = 0x5000c500a0000001
    attached SAS address = 0x50030480000002bf
    attached phy identifier = 26
    Invalid DWORD count = 255
    Running disparity error count = 254
    Loss of DWORD synchronization count = 2
    Phy reset problem count = 0
    Phy event descriptors:
     Invalid word count: 11
     Running disparity error count: 12
     Loss of dword synchronization count: 13
     Phy reset problem count: 14
relative target port id = 2
  generation code = 0
  number of phys = 1
  phy identifier = 1
    attached SAS device type: no device attached
    attached reason: unknown
    reason: unknown
    negotiated logical link rate: phy enabled; unknown rate
    attached initiator port: ssp=0 stp=0 smp=0
    attached target port: ssp=0 stp=0 smp=0
    SAS address = 0x5000c500a0000002
    attached SAS address = 0x0
    attached phy identifier = 0
    Invalid DWORD count = 7
    Running disparity error count = 7
    Loss of DWORD synchronization count = 7
    Phy reset problem count = 7
PAGE
  }
  local sas_out sas_want l='disk="/dev/sdx",type="scsi",serial_number="SN1",port="1"'
  sas_out=$(SGLOGS=_fake_sg_logs read_sas_log_pages /dev/sdx scsi SN1 2>/dev/null | grep -v "^#")
  sas_want="sas_port_info{${l},attached_sas_address=\"0x50030480000002bf\",attached_phy=\"26\"} 1
sas_phy_link_rate_gbps{${l}} 12
sas_phy_invalid_dwords_total{${l}} 255
sas_phy_running_disparity_errors_total{${l}} 254
sas_phy_dword_sync_losses_total{${l}} 2
sas_phy_reset_problems_total{${l}} 0"
  if [ "${sas_out}" = "${sas_want}" ]; then
    _ok "port 1 counters from the \"=\" rows; unattached port 2 emits nothing"
  else
    _bad "port 1 counters from the \"=\" rows; unattached port 2 emits nothing" \
         "$(diff <(printf '%s\n' "${sas_want}") <(printf '%s\n' "${sas_out}") | grep '^[<>]' | head -4 | tr '\n' ' ')"
  fi

  # 22. sg3_utils 1.37 (EL7) drops "SAS" from the device type and "count" from the last
  #     two counters. Page captured from an HGST HUH721212AL5200, with the
  #     port 1 counters changed so each row reads a distinct value.
  _fake_sg_logs_137() {
    [ "$2" = 0x18 ] || return 1
    cat <<'PAGE'
    HGST      HUH721212AL5200   A3D0
Protocol Specific port page for SAS SSP  (sas-2) [0x18]
relative target port id = 1
  generation code = 2
  number of phys = 1
  phy identifier = 0
    attached device type: expander device
    attached reason: SMP phy control function
    reason: unknown
    negotiated logical link rate: 12 Gbps
    attached initiator port: ssp=0 stp=0 smp=0
    attached target port: ssp=0 stp=0 smp=1
    SAS address = 0x5000cca200000015
    attached SAS address = 0x50030480000001bf
    attached phy identifier = 4
    Invalid DWORD count = 31
    Running disparity error count = 32
    Loss of DWORD synchronization = 33
    Phy reset problem = 34
    Phy event descriptors:
     Invalid word count: 0
     Running disparity error count: 0
     Loss of dword synchronization count: 0
     Phy reset problem count: 0
relative target port id = 2
  generation code = 2
  number of phys = 1
  phy identifier = 1
    attached device type: no device attached
    attached reason: unknown
    reason: power on
    negotiated logical link rate: phy enabled; unknown reason
    attached initiator port: ssp=0 stp=0 smp=0
    attached target port: ssp=0 stp=0 smp=0
    SAS address = 0x5000cca200000016
    attached SAS address = 0x0
    attached phy identifier = 0
    Invalid DWORD count = 7
    Running disparity error count = 7
    Loss of DWORD synchronization = 7
    Phy reset problem = 7
    Phy event descriptors:
     Invalid word count: 0
     Running disparity error count: 0
     Loss of dword synchronization count: 0
     Phy reset problem count: 0
PAGE
  }
  sas_out=$(SGLOGS=_fake_sg_logs_137 read_sas_log_pages /dev/sdx scsi SN1 2>/dev/null | grep -v "^#")
  sas_want="sas_port_info{${l},attached_sas_address=\"0x50030480000001bf\",attached_phy=\"4\"} 1
sas_phy_link_rate_gbps{${l}} 12
sas_phy_invalid_dwords_total{${l}} 31
sas_phy_running_disparity_errors_total{${l}} 32
sas_phy_dword_sync_losses_total{${l}} 33
sas_phy_reset_problems_total{${l}} 34"
  if [ "${sas_out}" = "${sas_want}" ]; then
    _ok "sg3_utils 1.37 spellings parse the same"
  else
    _bad "sg3_utils 1.37 spellings parse the same" \
         "$(diff <(printf '%s\n' "${sas_want}") <(printf '%s\n' "${sas_out}") | grep '^[<>]' | head -4 | tr '\n' ' ')"
  fi

  # 23. Declared HELP/TYPE reach the output through the real format_output: one pair per
  #     family although two disks each declare it, TYPE counter on a _total count, and a
  #     metric with no declaration keeps the generic pair. A family whose HELP or TYPE
  #     appears twice is rejected by strict parsers such as exporter_exporter.
  local fo
  fo=$({ SGLOGS=_fake_sg_logs read_sas_log_pages /dev/sdx scsi SN1
         SGLOGS=_fake_sg_logs read_sas_log_pages /dev/sdy scsi SN2
         echo 'device_smart_healthy{disk="/dev/sdx",type="scsi"} 1'; } 2>/dev/null | format_output)
  if [ "$(printf '%s\n' "$fo" | grep -c '^# HELP smartmon_sas_phy_invalid_dwords_total Invalid dwords ')" = 1 ] &&
     printf '%s\n' "$fo" | grep -qx '# TYPE smartmon_sas_phy_invalid_dwords_total counter' &&
     [ "$(printf '%s\n' "$fo" | grep -c '^smartmon_sas_phy_invalid_dwords_total{')" = 2 ] &&
     printf '%s\n' "$fo" | grep -qx '# HELP smartmon_device_smart_healthy SMART metric device_smart_healthy' &&
     printf '%s\n' "$fo" | grep -qx '# TYPE smartmon_device_smart_healthy gauge' &&
     [ -z "$(printf '%s\n' "$fo" | awk '/^# (HELP|TYPE) / {n[$2 " " $3]++} END {for (k in n) if (n[k] > 1) print k}')" ]; then
    _ok "declared HELP/TYPE once per family; undeclared metrics keep the generic pair"
  else
    _bad "declared HELP/TYPE once per family; undeclared metrics keep the generic pair" \
         "$(printf '%s\n' "$fo" | grep -E '^# (HELP|TYPE) smartmon_(sas_phy_invalid|device_smart)' | head -4 | tr '\n' ' ')"
  fi

  _head "Uncorrected read errors"
  # 24. SAS and SATA counters, under both of smartctl's names for 187, are copied to uncorrected_read_errors;
  # NVMe isn't, nor is either name on another ID. Every input line passes through unchanged, and
  # format_output keeps the declared HELP and TYPE.
  local input out ure
  input=$(printf '%s\n' \
          'scsi_read_uncorrected_errors{disk="/dev/sdh",type="scsi",serial_number="SN1"} 2' \
          'device_info{disk="/dev/sda",type="sat",serial_number="SN 2"} 1' \
          'reported_uncorrect_raw{disk="/dev/sda",type="sat",serial_number="SN 2",smart_id="187"} 3' \
          'reported_uncorrect_raw{disk="/dev/sdb",type="sat",serial_number="SN4",smart_id="187"} 1' \
          'uncorrectable_error_cnt_raw{disk="/dev/sdc",type="sat",serial_number="S3RK",smart_id="187"} 4' \
          'uncorrectable_error_cnt_raw{disk="/dev/sdd",type="sat",serial_number="SN5",smart_id="241"} 7' \
          'reported_uncorrect_raw{disk="/dev/sde",type="sat",serial_number="SN6",smart_id="5"} 8' \
          'media_and_data_integrity_errors_count_raw_value{disk="/dev/nvme0",type="nvme",serial_number="SN3"} 9')
  out=$(printf '%s\n' "$input" | add_uncorrected_read_errors)
  ure=$(printf '%s\n' "$out" | grep '^uncorrected_read_errors')
  fo=$(printf '%s\n' "$out" | format_output)
  if [ "$ure" = 'uncorrected_read_errors{disk="/dev/sdh",type="scsi",serial_number="SN1",source="scsi_read_uncorrected"} 2
uncorrected_read_errors{disk="/dev/sda",type="sat",serial_number="SN 2",source="ata_reported_uncorrect"} 3
uncorrected_read_errors{disk="/dev/sdb",type="sat",serial_number="SN4",source="ata_reported_uncorrect"} 1
uncorrected_read_errors{disk="/dev/sdc",type="sat",serial_number="S3RK",source="ata_uncorrectable_error_cnt"} 4' ] &&
     [ "$(printf '%s\n' "$out" | grep -v '^uncorrected_read_errors\|^#')" = "$input" ] &&
     printf '%s\n' "$fo" | grep -qxF '# HELP smartmon_uncorrected_read_errors Uncorrected read errors, SAS or SATA; source says which counter.' &&
     printf '%s\n' "$fo" | grep -qxF '# TYPE smartmon_uncorrected_read_errors gauge'; then
    _ok "SAS and SATA copied to uncorrected_read_errors, NVMe not"
  else
    _bad "SAS and SATA copied to uncorrected_read_errors, NVMe not" "$(printf '%s' "$ure" | tr '\n' ' ')"
  fi

  _head "Wear polarity"
  # 25. Through the real parse_smartctl_attributes, every wear name becomes 100 - VALUE,
  # whether it says life remaining or life used, and names with % or parentheses, which
  # the parser's name check would otherwise drop, still arrive. Each arrives once, as
  # percentage_used, the name NVMe and SAS use, and a row whose VALUE is --- gives none.
  # Through the real read_sas_log_pages, page 0x11 gives SAS the same name.
  local wear wear_all wear_out
  wear_out=$(printf '%s\n' \
         '231 SSD_Life_Left           0x0013   097   097   010    Pre-fail  Always       -       3' \
         '169 Lifetime_Remaining%     0x0000   090   090   000    Old_age   Offline      -       90' \
         '178 SSD_LifeLeft(0.01%)     0x0000   095   095   000    Old_age   Offline      -       9500' \
         '202 Perc_Rated_Life_Used    0x0018   096   096   000    Old_age   Offline      -       4' \
         '233 Media_Wearout_Indicator 0x0032   098   098   000    Old_age   Always       -       0' \
         '232 Remaining_Lifetime_Perc 0x0000   ---   ---   000    Old_age   Offline      -       98765' \
         | parse_smartctl_attributes /dev/sda sat TEST 2>/dev/null)
  wear=$(printf '%s\n' "$wear_out" \
         | sed -n 's/^percentage_used{.*smart_id="\([0-9]*\)"} \(.*\)$/\1=\2/p' | tr '\n' ' ')
  if [ "$wear" = "231=3 169=10 178=5 202=4 233=2 " ] && [ "$(printf '%s\n' "$wear_out" | wc -l)" -eq 5 ]; then
    _ok "every wear name is converted as 100 - VALUE, and arrives once"
  else
    _bad "every wear name is converted as 100 - VALUE, and arrives once" \
         "got '${wear}' in $(printf '%s\n' "$wear_out" | wc -l | tr -d ' ') lines, want '231=3 169=10 178=5 202=4 233=2 ' in 5"
  fi
  _fake_sg_logs_0x11() {
    [ "$2" = 0x11 ] || return 1
    printf 'Solid state media page  [0x11]\n  Percentage used endurance indicator: 7%%\n'
  }
  wear=$(SGLOGS=_fake_sg_logs_0x11 read_sas_log_pages /dev/sdx scsi SN1 2>/dev/null \
         | grep -E '^(scsi_ssd_endurance_pct_used|percentage_used)\{')
  if [ "$wear" = 'percentage_used{disk="/dev/sdx",type="scsi",serial_number="SN1"} 7' ]; then
    _ok "SAS endurance is exported as percentage_used"
  else
    _bad "SAS endurance is exported as percentage_used" "$(printf '%s' "$wear" | tr '\n' ' ')"
  fi
  # Behind MegaRAID the figure comes from smartctl -A instead; directly attached,
  # it must not, or it would be exported twice.
  local scsi_a='Current Drive Temperature:     31 C
Percentage used endurance indicator: 6%'
  wear=$(printf '%s\n' "$scsi_a" | parse_smartctl_scsi_attributes /dev/bus/0 megaraid,5 SN5 \
         | grep -E '^(scsi_ssd_endurance_pct_used|percentage_used)\{')
  wear_all=$(printf '%s\n' "$scsi_a" | parse_smartctl_scsi_attributes /dev/sdx scsi SN1 \
             | grep -E '^(scsi_ssd_endurance_pct_used|percentage_used)\{')
  if [ "$wear" = 'percentage_used{disk="megaraid,5",type="megaraid,5",serial_number="SN5"} 6' ] &&
     [ -z "$wear_all" ]; then
    _ok "SAS endurance behind MegaRAID comes from smartctl -A, and only there"
  else
    _bad "SAS endurance behind MegaRAID comes from smartctl -A, and only there" \
         "megaraid: '$(printf '%s' "$wear" | tr '\n' ' ')' direct: '$(printf '%s' "$wear_all" | tr '\n' ' ')'"
  fi

  _head "Serial numbers"
  # 26. device_info (parse_smartctl_info) and the attribute series (read_serial_number)
  # get the same serial, whole and uppercased, and the SATA attribute path, which
  # lowercases metric names, leaves the labels as they are.
  local info sn_info sn_attr sata_out
  info=$(printf 'Device Model:     Samsung SSD 860 EVO 1TB\nSerial Number:    s3rk 01x  \n')
  sn_info=$(printf '%s\n' "$info" | parse_smartctl_info /dev/sda sat 2>/dev/null \
            | sed -n 's/^device_info{.*serial_number="\([^"]*\)".*/\1/p')
  sn_attr=$(printf '%s\n' "$info" | read_serial_number)
  sata_out=$(printf '9 Power_On_Hours 0x0032 099 099 000 Old_age Always - 1234\n' \
             | parse_smartctl_attributes /dev/sda sat "$sn_attr" 2>/dev/null)
  if [ "$sn_info" = "S3RK 01X" ] && [ "$sn_attr" = "$sn_info" ] &&
     [ "$sata_out" = 'power_on_hours_value{disk="/dev/sda",type="sat",serial_number="S3RK 01X",smart_id="9"} 99
power_on_hours_raw{disk="/dev/sda",type="sat",serial_number="S3RK 01X",smart_id="9"} 1.234000e+03' ]; then
    _ok "one uppercased serial on device_info and on the attribute series"
  else
    _bad "one uppercased serial on device_info and on the attribute series" \
         "device_info '${sn_info}', attributes '${sn_attr}': $(printf '%s' "$sata_out" | tr '\n' ' ')"
  fi

  printf '\n%d passed, %d failed, %d skipped\n' "$pass" "$fail" "$skip"
  [ "$fail" -eq 0 ]
}

if [ "${1:-}" = "--self-test" ]; then
  self_test
  exit $?
fi

SMARTCTL="/usr/sbin/smartctl"

smartctl_version="$($SMARTCTL -V | head -n1 | awk '$1 == "smartctl" {print $2}')"

echo "smartctl_version{version=\"${smartctl_version}\"} 1" | format_output

if [[ "$(expr "${smartctl_version}" : '\([0-9]*\)\..*')" -lt 6 ]]; then
  exit
fi

device_list="$($SMARTCTL --scan-open | awk '/^\/dev/{print $1 "|" $3}')"

for device in ${device_list}; do
  disk="$(echo ${device} | cut -f1 -d'|')"
  type="$(echo ${device} | cut -f2 -d'|')"

  active=1

  # Behind MegaRAID, label the disk by its -d type, e.g. sat+megaraid,3
  if [[ "${disk}" == /dev/bus/* ]]; then
    activedisk=${type}
  else
    activedisk=${disk}
  fi

  # Check if the device is in a low-power mode
  $SMARTCTL -n standby -d "${type}" "${disk}" > /dev/null || active=0

  echo "device_active{disk=\"${activedisk}\",type=\"${type}\"}" "${active}"
  # Skip further metrics to prevent an inactive device from spinning up
  test ${active} -eq 0 && continue

  # Get the SMART information and health
  device_info=$($SMARTCTL  -i -H -d "${type}" "${disk}")
  echo "$device_info" | parse_smartctl_info "${disk}" "${type}"
  serial_number=$(echo "$device_info" | read_serial_number)

  # Get the SMART attributes
  case ${type} in
  sat) $SMARTCTL -A -d "${type}" "${disk}" | parse_smartctl_attributes "${disk}" "${type}" "${serial_number}" ;;
  sat+megaraid*) $SMARTCTL -A -d "${type}" "${disk}" | parse_smartctl_attributes "${disk}" "${type}" "${serial_number}" ;;
  scsi) $SMARTCTL -A -d "${type}" "${disk}" | parse_smartctl_scsi_attributes "${disk}" "${type}" "${serial_number}" ;;
  nvme) $SMARTCTL -A -d "${type}" "${disk}" | parse_smartctl_nvme_attributes "${disk}" "${type}" "${serial_number}" ;;
  megaraid*) $SMARTCTL -A -d "${type}" "${disk}" | parse_smartctl_scsi_attributes "${disk}" "${type}" "${serial_number}" ;;
  *)
    echo "vsmartmon: unsupported device type ${type}; expected sat, scsi, nvme, or megaraid" >&2
    continue
    ;;
  esac

  # Behind MegaRAID, label the disk by its -d type, e.g. sat+megaraid,3
  if [[ "${disk}" == /dev/bus/* ]]; then
    disk=${type}
  fi

done | add_uncorrected_read_errors | format_output
