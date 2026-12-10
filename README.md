# oci-gpu-hunter

Version 1.0.3 (created 2026-12-10, updated 2026-12-10). Author: Sergio Farfan <sergio.farfan@gmail.com>. License: MIT (see LICENSE).

Small Bash tools for hunting GPU capacity on Oracle Cloud Infrastructure (OCI) with the OCI CLI.
They run on macOS bash 3.2 and on bash 5, need the OCI CLI, standard Unix tools and, for the two launchers, a
working `python3`, and are shellcheck-clean.

| Tool | What it does | Changes anything? |
|---|---|---|
| `bin/gpu-scout.sh` | Asks the compute capacity report which shapes (A10 GPU shapes by default, any with `--shapes`) have host capacity in one availability domain, and optionally reads a service limit's free count. Can loop and alert. | No, read-only |
| `bin/gpu-grab.sh` | Launches one or more instances from launch bodies and retries until every named instance is live. | Yes, launches billable instances |
| `bin/gpu-limit-watch.sh` | Waits until a service limit is raised, then launches one instance. | Yes, launches one billable instance |

## Two different problems

A launch can fail for two reasons that look alike and need different answers.

- **Service limit.** Your tenancy is not allowed enough of a resource (for example `gpu-a10-count`).
  The API answers `LimitExceeded`. Only a limit increase request fixes it. `gpu-limit-watch.sh` waits for it.
  `limits resource-availability get` shows how much of a limit is still free.
- **Host capacity.** The limit is fine, but the data center has no free hardware of that shape right now.
  The API answers "Out of host capacity". Nothing you request changes it; you wait or try another
  availability domain, region or shape. `gpu-scout.sh` shows it, `gpu-grab.sh` retries until it clears.

The capacity report is a hint, not a promise: capacity can be gone by the time you launch. Only a capacity
reservation holds capacity, and it bills from the moment it is created.

## Before you hunt: prerequisites

The tools catch a host only if everything except the host is ready in the hunted region. They work for any shape the region offers; the A10 shapes are only the scout's default list.

1. **The shape is offered there.** `oci compute shape list --compartment-id <compartment> --availability-domain <AD> --all --query 'data[].shape'` lists what the availability domain can launch; a capacity report answer of `HARDWARE_NOT_SUPPORTED` means the shape is not stocked there. Find the limit that governs the shape family with `oci limits definition list --compartment-id <tenancy> --service-name compute --all --query 'data[].name'`.
2. **The region is subscribed** by a tenancy administrator. A new region can answer 401 for a few minutes after the subscription is ready.
3. **The service limit is already high enough** in that region and availability domain for one instance of the shape (for example `gpu-a10-count` 2 for VM.GPU.A10.2, 4 for BM.GPU.A10.4). A new region can start at 0; file the limit increase request before the hunt. Stopped instances count toward limits.
4. **A VCN and subnet in the hunted region.** The launch body needs a `subnetId` there; subnets are regional. A private subnet is enough.
5. **An image OCID for that region** that supports the shape; image OCIDs are regional.
6. **A complete launch body** (compartment, availability domain, shape, image, subnet, SSH public key). Check it with `gpu-grab.sh --dry-run`.
7. **IAM**, with your own group and compartments (Oracle common policies, core services reference, service limits overview):

```text
Allow group GpuHunters to manage compute-capacity-reports in tenancy
Allow group GpuHunters to manage instance-family in compartment <compartment>
Allow group GpuHunters to use virtual-network-family in compartment <network-compartment>
Allow group GpuHunters to read app-catalog-listing in tenancy
Allow group GpuHunters to inspect limits in tenancy
Allow group GpuHunters to read resource-availability in tenancy
```

8. **Tools:** the OCI CLI with a profile for the hunted region; python3 for `gpu-grab.sh` and `gpu-limit-watch.sh`.

## Quick start

Requirements: the OCI CLI, configured (`oci setup config`), and permission to read limits and
launch instances in the target compartment.

```sh
# 1. Look first (read-only). The capacity report needs the tenancy (root compartment) OCID.
export OCI_TENANCY=<tenancy ocid>
bin/gpu-scout.sh --ad <availability domain> --limit-name gpu-a10-count

# 2. Same, repeated every 10 minutes, with a notification and a log, until something is AVAILABLE.
bin/gpu-scout.sh --ad <availability domain> --loop 10 --log scout.log

# 3. Copy examples/launch-body.example.json, fill in your own values, then rehearse.
bin/gpu-grab.sh --body my-body.json --dry-run

# 4. Run for real: retry every 3 minutes until every named instance exists.
bin/gpu-grab.sh --body my-body.json --body my-second-body.json --interval 3

# 5. ALTERNATIVELY, when the limit is the problem: wait for a limit increase and launch once.
#    Use step 4 or step 5 for a given instance name, not both: they share one lock per name,
#    so the second one refuses to start (exit 5).
bin/gpu-limit-watch.sh --limit-name gpu-a10-count --need 2 --tenancy <tenancy ocid> \
  --ad <availability domain> --body my-body.json --interval 120
```

An availability-domain limit such as `gpu-a10-count` needs `--ad`, while a regional limit must not get one (the API
answers 400). The scout reads the limit with the AD by default; use `--limit-scope region` for a regional limit.

Every tool takes `--profile` and `--region` (or reads `OCI_CLI_PROFILE` and `OCI_CLI_REGION`) and passes
them to the CLI only when set. `--help` prints the usage. Exit codes are in the header of each script.

### gpu-scout.sh

Prints a Markdown table and one status line:

```
| Shape | Capacity |
|---|---|
| VM.GPU.A10.1 | OUT_OF_HOST_CAPACITY |
| VM.GPU.A10.2 | AVAILABLE |
| BM.GPU.A10.4 | OUT_OF_HOST_CAPACITY |

2026-12-10T12:00:00Z limit_free=4 status=ok
```

Exit 0 nothing available, 10 something AVAILABLE, 1 degraded (a call failed, shown as `ERR_<rc>`),
2 bad arguments. With `--loop MIN` it repeats until the first AVAILABLE. With `--log FILE` it appends one
`key=value` line per run. The alert is a macOS notification, else `notify-send`, else the terminal bell;
`--quiet` turns it off.

### gpu-grab.sh

Each try lists the live instances of the compartment first (not TERMINATED or TERMINATING). A name already
held is skipped; each missing body is launched in order until one reports "Out of host capacity".

- Retried: "Out of host capacity", HTTP 429 and 5xx, and timeouts or connection errors (no HTTP status), the last
  up to `--max-net-errors` tries in a row (default 12). An error without a status that is not a timeout (bad
  profile, missing config) stops at once.
- After a retried launch error the next try waits at least 60 seconds and lists first. A launch that reached
  OCI is therefore found by the list and never repeated. The installed CLI (3.97.1 when this was written) has
  no retry-token option for `compute instance launch`, so list-first is the guard. The launch runs with the
  CLI global option `--no-retry`, so the CLI never re-sends a launch on its own; reads keep the CLI retries.
- Any other 4xx stops (exit 1). A name held twice, or held with a different shape than its body, stops (exit 4).
- `--max-tries N` ends with exit 3. One lock directory per instance name, under `$TMPDIR/gpu-hunter-locks/` and
  shared with `gpu-limit-watch.sh`, keeps an overlapping run out (exit 5). A lock whose pid is gone is taken over
  by rename; two copies starting in the same instant on one stale lock can still, rarely, both start.
  `--dry-run` is one pass: it lists, prints what it would launch and exits 0 without a lock; any error on that
  pass exits 1.

A launch body is the JSON for `oci compute instance launch --from-json`. All bodies need a unique
`displayName` and the same `compartmentId`. The tools read the top-level `displayName`, `shape` and
`compartmentId` (with `python3 -I`, so `createVnicDetails.displayName` is never taken for the instance name).
Each body is copied first, and the copy is parsed and launched, so an edit of the original during a run changes
nothing. `gpu-grab.sh` and `gpu-limit-watch.sh` refuse to run (exit 2) without a working `python3`: a grep cannot
tell a top-level `displayName` from a nested one, and a wrong name defeats the list-first guard. On macOS,
`/usr/bin/python3` is a shim that asks for the Command Line Tools (`xcode-select --install`) until they are
installed; the scout needs no python3.

### gpu-limit-watch.sh

Polls `limits resource-availability get` and reads `data.available`. It is the limit minus what the compartment
already uses, which is what a launch needs; `limits value list` returns the limit value only. Not every limit
supports it (the API answers 404), which stops the run. Once the free count reaches `--need` it lists first and
launches only if no live instance holds the body's name. Limit, capacity, 429, 5xx and timeout errors on the launch
wait 60 seconds and go round again; anything else stops. After a launch that may have reached OCI (5xx, timeout) the
next pass lists before it reads the limit, because that launch used up free count and the limit alone would never
show it. `--max-net-errors` (default 12) bounds timeouts in a row. `--dry-run` makes a single check, never launches
and exits 1 on any error.

## Safety

- `gpu-scout.sh` is read-only. A capacity report reserves nothing.
- `gpu-grab.sh` and `gpu-limit-watch.sh` launch billable instances. Run `--dry-run` first. Costs are yours;
  GPU shapes are expensive, and stopped instances can still bill (see the billing page below).
- Only a capacity reservation holds capacity, and it bills immediately. These tools never create one.
- Read the launch body twice: shape, availability domain, subnet and image are yours to check.
- Run one launcher per instance name; the shared lock enforces it.
- Do not leave a loop running unattended without `--max-tries` or `--max-checks` unless you mean to.

## Tests

Offline: a stub stands in for the CLI (`tests/oci-stub`, selected through `OCI_BIN`), sleep and the clock are
stubbed, and nothing calls OCI. The harness runs the tools with a restricted PATH and refuses to start if a program named `oci` is on it
(`tests/test_preflight.sh` proves the guard fires, by adding the real CLI's directory through `TEST_EXTRA_PATH`).

```sh
tests/run_all.sh
```

It runs every test file under every bash it finds (`/bin/bash`, `/opt/homebrew/bin/bash`,
`/usr/local/bin/bash`; override with `BASHES="/path/a /path/b"`) and runs shellcheck when installed. A single file:
`TEST_BASH=/bin/bash tests/test_gpu_grab.sh`.

## References

- Out of host capacity error: https://docs.oracle.com/en-us/iaas/Content/Compute/known-issues.htm#out-of-host-capacity-error-when-creating-compute-instances
- Capacity reservations: https://docs.oracle.com/en-us/iaas/Content/Compute/Tasks/reserve-capacity.htm
- Billing for stopped instances: https://docs.oracle.com/en-us/iaas/Content/Compute/Tasks/resource-billing-stopped-instances.htm
- Compute shapes: https://docs.oracle.com/en-us/iaas/Content/Compute/References/computeshapes.htm

## Licence

MIT, copyright 2026 Sergio Farfan. See `LICENSE`.
