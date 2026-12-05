# vsmartmon.sh

Drive health metrics for SATA, SAS, and NVMe drives, including drives behind
LSI/Broadcom MegaRAID controllers, written in the Prometheus text format. It
works with the Prometheus node_exporter textfile collector. It normalizes what
drives report so that a query need not know each drive's vendor or model.

## Why normalize

SMART defines how drives report attributes, not what the attributes mean, and
vendors differ widely. SATA SSDs alone report wear under many names and at
several attribute IDs:

* `SSD_Life_Left`
* `Percent_Lifetime_Remain`
* `Media_Wearout_Indicator`
* `Wear_Leveling_Count`
* `Lifetime_Left`
* `Percent_Lifetime_Used`
* `Remaining_Lifetime_Perc`
* `Lifetime_Remaining%`

Some names say life remaining and others life used, and the name doesn't say
which way RAW runs: on Micron SSDs, `Percent_Lifetime_Remain` has a RAW that
counts life used. NVMe has one standard field, `Percentage_Used`. Collectors
that copy attributes through one for one leave every query to sort this out
per model, and most queries never do.

`vsmartmon.sh` does that work once:

* Each wear attribute name in smartmontools' drive database, the eight above
  among them, is exported as NVMe's `percentage_used`, converted as
  100 - VALUE. VALUE starts at 100 and counts down whichever way the name
  reads, so the conversion is the same for every name. A wear attribute that
  smartctl shows with no normalized VALUE (`---`) gives no `percentage_used`,
  rather than reading as fully worn.
* Serial numbers are uppercased on every series, so all of a drive's series
  carry the same `serial_number`.
* A SKU table maps each part number to a canonical vendor, product, capacity,
  form factor, interface, security variant, indirection unit, and rated
  endurance from the vendor datasheet. It covers about 700 part numbers.
* Counters that `smartctl -A` does not show are read from log pages directly:
  `sg_logs` pages for SAS (pending defects, SAS phy errors, uncorrected
  errors, SSD endurance), and the OCP 0xC0 and Intel/Solidigm 0xCA pages for
  NVMe (bad NAND blocks, XOR recoveries, NAND bytes written). Log-page probes
  are gated per model, because probing an unsupported NVMe page permanently
  increments the drive's error-log counter.
* The NVMe PCIe link is exported with both the drive's and the slot's
  capabilities, so an alert can catch a drive running below the link it
  should have.

## Requirements

* Linux, with bash, a POSIX awk (gawk is not required), and the GNU versions
  of `sed`, `grep`, `find`, and coreutils.
* Root, since `smartctl`, `nvme`, and `sg_logs` need it to query drives.
* smartmontools 6.0 or later. The script runs `/usr/sbin/smartctl`.
* Optional: nvme-cli, for the NVMe OCP and Intel/Solidigm log pages. It is
  looked for at `/usr/sbin/nvme`, `/usr/bin/nvme`, `/sbin/nvme`, and
  `/bin/nvme`.
* Optional: sg3_utils (`sg3-utils` on Debian and Ubuntu), for the SAS log
  pages read with `sg_logs`.

Without the optional tools, the metrics that need them are left out and the
rest are collected as usual.

## Running it with the node_exporter textfile collector

`vsmartmon.sh` writes metrics to stdout and takes no arguments other than
`--self-test` (below). node_exporter
reads `*.prom` files from the directory given by
`--collector.textfile.directory`, so run the script from cron, write its output
to a temporary file in that directory, and rename the file into place, so that
node_exporter never reads a partial file. For example, with the script
installed as `/usr/local/sbin/vsmartmon.sh`, a wrapper such as this one,
installed as `/usr/local/sbin/vsmartmon-cron`:

```sh
#!/bin/sh
dir=/var/lib/node_exporter/textfile_collector
tmp="$dir/vsmartmon.prom.$$"
/usr/local/sbin/vsmartmon.sh > "$tmp"
if [ -s "$tmp" ]; then
  mv "$tmp" "$dir/vsmartmon.prom"
else
  # No output: remove the old file rather than keep serving stale values.
  rm -f "$tmp" "$dir/vsmartmon.prom"
fi
```

run every few minutes from `/etc/cron.d`, under `flock -n` so that a slow run
is skipped rather than stacked:

```
*/7 * * * * root /usr/bin/flock -n /run/lock/vsmartmon.lock /usr/local/sbin/vsmartmon-cron
```

A drive in standby is reported by `device_active` and is not queried further,
so that collection does not spin it up. The script does not detect virtual
machines, whose virtual disks have no meaningful SMART data; to skip them, have
the wrapper exit early there.

## Metrics

Every series is prefixed `smartmon_`. The ones most useful for alerting:

| Metric | Meaning |
|--------|---------|
| `device_info` | Identity labels from the SKU table: vendor, product, capacity, form factor, firmware, and more |
| `percentage_used` | Rated life consumed, 0 = new, on every SSD that reports wear: NVMe, SATA, and SAS. A SATA drive with more than one wear attribute has one series per attribute, by `smart_id` |
| `host_bytes_written`, `device_rated_endurance_bytes` | NVMe host writes (from Data Units Written) and rated endurance, both in bytes; divide one by the other for endurance used |
| `device_sku_unrecognized` | 1 for each drive with no SKU table entry; the labels say what to add |
| `device_rated_endurance_missing` | 1 for each recognized SSD with no rated endurance on file |
| `nvme_ocp_bad_user_nand_blocks_raw`, `nvme_ocp_xor_recovery_count` | Defect-driven block retirement, which wear counters do not show |
| `scsi_grown_defects`, `scsi_pending_defect_count` | SAS reallocation and pending defects |
| `sas_phy_invalid_dwords_total` and the other `sas_phy_*` counters | Link errors between the drive and its expander or HBA |
| `uncorrected_read_errors` | SAS and SATA uncorrected reads under one name |
| `device_pcie_link_speed_gts`, `device_pcie_link_speed_expected_gts` | Negotiated and expected NVMe link speed; widths likewise |

Behind a MegaRAID controller, `sg_logs` cannot reach SAS drives, so the
metrics it supplies are missing for them: `scsi_grown_defects`,
`scsi_pending_defect_count`, the `sas_phy_*` counters, and the SAS part of
`uncorrected_read_errors`. Their wear and grown defects still come through,
from `smartctl -A`, as `percentage_used` and `grown_defects_count_raw_value`.

## Adding a drive

When `device_sku_unrecognized` fires, add an arm for the part number to the
SKU table in `parse_smartctl_info`. The comment above the table lists the
fields, and the notes at the top of `parse_smartctl_info` say where rated
endurance must come from. Set `ocp=1` only after checking on the drive itself
that it answers OCP log page 0xC0 with a valid GUID; that check costs one
error-log entry on a drive without the page. Then run:

```
bash vsmartmon.sh --self-test
```

The self-test checks the table's structure, resolves a corpus of real model
strings, reconciles each arm's endurance figures, and drives the parsers with
captured device output. It exits non-zero on any failure. Run it on Linux.

## Credits

`vsmartmon.sh` is derived from `smartmon.sh` in
[prometheus-community/node-exporter-textfile-collector-scripts](https://github.com/prometheus-community/node-exporter-textfile-collector-scripts)
(Apache License 2.0), which was informed by Samuel Behan's 2012 collectd
smartmontools script. The upstream header notice, including the credit to
Samuel Behan, is kept at the top of `vsmartmon.sh`.

## No warranty, no support

This software is provided "as is", without warranties or conditions of any
kind; see the License. There is no commitment to support or maintain it, or to
respond to issues or pull requests.

## License

Apache License 2.0; see [LICENSE](LICENSE).
