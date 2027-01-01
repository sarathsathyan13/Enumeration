# Enumeration

Shell scripts to automate subdomain enumeration and liveness checking using `assetfinder` and `httprobe`.

> Intended for use only against domains and assets you own or are explicitly authorized to test.

## Requirements

- **assetfinder**:
  ```bash
  go install github.com/tomnomnom/assetfinder@latest
  ```
- **httprobe**:
  ```bash
  go install github.com/tomnomnom/httprobe@latest
  ```
- Standard utilities: `bash`, `sort`, `awk`, `sed`, `mktemp`, `date`
- Optional: `timeout` (GNU coreutils) to enforce `assetfinder` timeouts

Ensure `$(go env GOPATH)/bin` is on your `PATH`.

## Setup

```bash
git clone https://github.com/sarathsathyan13/Enumeration.git
cd Enumeration
chmod +x subrecon.sh autoEnumeration.sh
```

## Usage

### `subrecon.sh` (recommended)

Isolated, timestamped output directories per run (safe for concurrent or repeated runs), configurable concurrency and timeouts, scope filtering, and atomic output writes.

```bash
./subrecon.sh example.com
./subrecon.sh -o ./results -c 50 -t 3000 -T 90 -S example.com
```

| Option | Description | Default |
| --- | --- | --- |
| `-o DIR` | Output base directory | `./recon_output` |
| `-c N` | `httprobe` concurrency | `20` |
| `-t MS` | `httprobe` per-request timeout (ms) | `5000` |
| `-T SEC` | `assetfinder` timeout in seconds (`0` to disable) | `120` |
| `-S` | Pass `--prefer-https` to `httprobe` | off |
| `-h` | Show help and exit | — |

Results are saved to `<output_dir>/<domain>/<YYYYMMDD_HHMMSS_XXXXXX>/sorted_alive_subs.txt`.

### `autoEnumeration.sh`

Simple interface that writes results directly to `./sorted_alive_subs.txt` in the current directory while still applying input validation, scope filtering, C-locale sorting, atomic writes, and error/signal cleanup.

```bash
./autoEnumeration.sh example.com
```

Optional environment variable overrides:

| Variable | Description | Default |
| --- | --- | --- |
| `CONCURRENCY` | `httprobe` concurrency | `20` |
| `HTTP_TIMEOUT_MS` | `httprobe` per-request timeout (ms) | `5000` |
| `ASSETFINDER_TIMEOUT_S` | `assetfinder` timeout in seconds (`0` to disable) | `120` |

## Exit codes

- `0` — Success (including when 0 candidate or 0 alive subdomains are found)
- `1` — Runtime, missing dependency, timeout, or tool error
- `2` — Invalid usage or arguments
- `130` / `143` — Interrupted (`SIGINT`) / terminated (`SIGTERM`)

