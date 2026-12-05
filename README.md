# WSL Windows Certificate Sync

## Description
This script (`cert-wsl.sh`) syncs the trusted root certificates from Windows into WSL (Windows Subsystem for Linux). It reads the certificates from the Windows certificate store with PowerShell and installs them in the WSL system certificate store. This helps when tools in WSL such as `curl`, `git` or `apt-get` fail with certificate errors that don't happen on Windows, for example behind a corporate proxy that inspects TLS traffic.

## License
This project is licensed under the **Apache 2.0 License**.

## Features
- Reads root certificates from the Windows `LocalMachine\Root` store, and optionally intermediate CAs from `LocalMachine\CA`
- Skips expired and not-yet-valid certificates, and anything OpenSSL can't read
- Passes certificates straight from PowerShell to WSL, with no files in a shared Windows folder
- Replaces the previously imported set on each run, so certificates removed from Windows stop being trusted in WSL
- Leaves the WSL store untouched if the Windows export fails or returns nothing
- Tests an HTTPS URL against the WSL certificate store and explains why it failed

## Requirements
- **WSL** with Windows interop enabled (the default)
- **Windows PowerShell** (`powershell.exe`), which is included with Windows
- A Debian or Ubuntu based distribution with `ca-certificates` and `update-ca-certificates`
- **OpenSSL**, used to check every certificate before it's imported
- **cURL**, needed only for `-t`
- **Root privileges** (`sudo`) for `-u` and `-r`

The script checks for the commands it needs and lists any that are missing. On Debian or Ubuntu, install them with:
```sh
sudo apt-get install ca-certificates openssl curl
```

## Installation
1. Copy the script to a directory in WSL:
   ```sh
   sudo cp cert-wsl.sh /usr/local/bin/
   sudo chmod +x /usr/local/bin/cert-wsl.sh
   ```
2. The script uses `/mnt/c/WINDOWS/System32/WindowsPowerShell/v1.0/powershell.exe`. If that path doesn't exist, it looks for `powershell.exe` on `PATH`. You can also set the path yourself with the `POWERSHELL` environment variable (use `sudo env POWERSHELL=... cert-wsl.sh -u`, because `sudo` drops most environment variables).

## Usage
```sh
sudo cert-wsl.sh [options]
```

### Options
| Option | Description | Needs root |
| --- | --- | --- |
| `-u` | Update: replace the imported Windows certificates in WSL with the current ones | Yes |
| `-r` | Reset: remove all imported Windows certificates and go back to the distribution's defaults. Use it alone | Yes |
| `-i` | Also import intermediate CAs from the Windows `CA` store. Use it with `-u` or `-n` | — |
| `-t URL` | Test an HTTPS URL or `host[:port][/path]` against the WSL certificate store | No |
| `-n` | Dry-run: list the certificates that `-u` would import, without changing anything | No |
| `-d` | Debug: detailed logs | — |
| `-v` | Verbose: even more detailed logs, including curl's full output for `-t` | — |
| `-h` | Show help | — |

Only one of `-u`, `-t` and `-n` can be used at a time. `-r` must be used alone (apart from `-d` or `-v`), and `-d` can't be combined with `-v`. The script stops with an error if you combine options that don't go together.

### Intermediate certificates (`-i`)
By default only root certificates are imported. Some corporate setups also need intermediate certificates, because servers don't always send the full chain. `-i` adds the certificates from the Windows `CA` store. Self-signed certificates in that store are skipped, so they are never treated as trusted roots. Run `cert-wsl.sh -n -i` first to see what would be added.

### Examples

List the certificates that would be imported, without changing anything:
```sh
cert-wsl.sh -n
```

Replace the imported certificates with the current Windows root certificates:
```sh
sudo cert-wsl.sh -u
```

Include intermediate CAs, with debug logs:
```sh
sudo cert-wsl.sh -u -i -d
```

Check that a site validates:
```sh
cert-wsl.sh -t example.com
cert-wsl.sh -t https://internal.example.com:8443/health
```

Remove everything that was imported from Windows:
```sh
sudo cert-wsl.sh -r
```

### Exit codes
The script exits with `0` on success and `1` on any error, including a failed `-t` test, so you can use it in other scripts.

## How it works
1. PowerShell reads the Windows certificate store(s), skips certificates that aren't valid now, and writes the rest to its output in PEM format.
2. The script splits that output into one `.crt` file per certificate (named by thumbprint) in a private temporary folder, and checks each file with OpenSSL.
3. It empties `/usr/local/share/ca-certificates/windows/`, copies in the new certificates, and runs `update-ca-certificates --fresh`.
4. The temporary folder is deleted when the script exits.

## Debugging
Run any action with `-d` or `-v` to see each certificate that is exported or skipped:
```sh
cert-wsl.sh -n -d
```

Inspect an imported certificate:
```sh
openssl x509 -in /usr/local/share/ca-certificates/windows/<thumbprint>.crt -noout -text
```

When `-t` fails, the message says what kind of failure it was:
- **Certificate verification failed:** the server's certificate isn't trusted, or doesn't match the host name. Try `-u`, or `-u -i` if the server doesn't send its intermediate certificates.
- **TLS error:** a TLS problem other than trust, for example a protocol or cipher mismatch.
- **Could not resolve host, Could not connect, or Connection timed out:** a network problem, not a certificate problem.

## To-Do
- **Optional**: choose which Windows certificate stores to read from, beyond Root and CA.
- Support distributions that don't use `update-ca-certificates` (for example Fedora or Arch with `update-ca-trust`).

## Contributing
If you would like to contribute, fork the repository and submit a pull request with improvements or bug fixes.
