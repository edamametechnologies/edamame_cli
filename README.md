# EDAMAME CLI

This is a complete interface to EDAMAME Core services.
It works with both the EDAMAME Security app and EDAMAME Posture.

## Installation

### Linux (Debian/Ubuntu/Raspbian)

#### APT Repository Method (Recommended)

> **Raspberry Pi Users**: EDAMAME CLI fully supports Raspberry Pi OS (formerly Raspbian) on all Raspberry Pi models.
```bash
# Download the EDAMAME GPG Key and display its fingerprint
wget -O edamame.key https://edamame.s3.eu-west-1.amazonaws.com/repo/public.key
gpg --show-keys --with-fingerprint edamame.key
# The fingerprint must be D1C5 8B47 675E 4867 92DA  FBAE 42A2 002B 57F1 A203.
# Do not continue if it is different.

# Install the key
gpg --dearmor < edamame.key | sudo tee /usr/share/keyrings/edamame.gpg > /dev/null

# Add the Repository
# arch=amd64 is for a 64-bit x86 system. Write arch=arm64 on a 64-bit ARM system
# (a Raspberry Pi running a 64-bit OS), arch=armhf on a 32-bit one, arch=i386 on
# 32-bit x86. `dpkg --print-architecture` prints the value for your system.
echo "deb [arch=amd64 signed-by=/usr/share/keyrings/edamame.gpg] https://edamame.s3.eu-west-1.amazonaws.com/repo stable main" | sudo tee /etc/apt/sources.list.d/edamame.list

# Install EDAMAME CLI
sudo apt update
sudo apt install edamame-cli
```

#### Alpine APK Repository Method
```bash
# One command: each step runs only if the one before it succeeded, so a public
# key whose SHA-256 is not the expected one stops it before the key is installed
# and before the repository is added. The repository line is added only when
# /etc/apk/repositories does not hold it yet: running the command again adds
# nothing.
wget -O edamame.rsa.pub "https://edamame.s3.eu-west-1.amazonaws.com/repo/alpine/v3.15/main/$(apk --print-arch)/edamame.rsa.pub" &&
    echo "32bb30b9b83d56a84d65155c7e04095da4a554ec451627dcdd789ac4ede89d7c  edamame.rsa.pub" | sha256sum -c - &&
    sudo cp edamame.rsa.pub /etc/apk/keys/ &&
    { grep -qxF "https://edamame.s3.eu-west-1.amazonaws.com/repo/alpine/v3.15/main" /etc/apk/repositories ||
        echo "https://edamame.s3.eu-west-1.amazonaws.com/repo/alpine/v3.15/main" | sudo tee -a /etc/apk/repositories; } &&
    sudo apk update &&
    sudo apk add edamame-cli
```

#### Manual Binary Installation
Download the appropriate binary for your architecture from the [releases page](https://github.com/edamametechnologies/edamame_cli/releases):
- **x86_64**: `edamame_cli-VERSION-x86_64-unknown-linux-gnu`
- **i686**: `edamame_cli-VERSION-i686-unknown-linux-gnu`
- **aarch64**: `edamame_cli-VERSION-aarch64-unknown-linux-gnu`
- **armv7**: `edamame_cli-VERSION-armv7-unknown-linux-gnueabihf`
- **x86_64 musl (Alpine)**: `edamame_cli-VERSION-x86_64-unknown-linux-musl`
- **aarch64 musl (Alpine)**: `edamame_cli-VERSION-aarch64-unknown-linux-musl`

```bash
chmod +x edamame_cli-*
sudo mv edamame_cli-* /usr/local/bin/edamame_cli
```

### macOS

#### Homebrew Installation (Recommended)
```bash
# Install EDAMAME CLI
# Fully-qualified name self-trusts the EDAMAME tap (Homebrew 6.0.0 Tap Trust)
brew install edamametechnologies/tap/edamame-cli
```

#### Manual Binary Installation
Download the universal macOS binary from the [releases page](https://github.com/edamametechnologies/edamame_cli/releases):
- **Universal**: `edamame_cli-VERSION-universal-apple-darwin`

```bash
chmod +x edamame_cli-*
sudo mv edamame_cli-* /usr/local/bin/edamame_cli
```

### Windows

#### Chocolatey Installation (Recommended)
```powershell
choco install edamame-cli
```

#### Manual Binary Installation
Download the Windows binary from the [releases page](https://github.com/edamametechnologies/edamame_cli/releases):
- **x86_64**: `edamame_cli-VERSION-x86_64-pc-windows-msvc.exe`

Rename to `edamame_cli.exe`, move to a permanent location, and add to your system PATH.

## Usage

```bash
# Basic usage
edamame_cli [OPTIONS] <COMMAND>

# Global options
-v, --verbose     # Increase verbosity (-v: info, -vv: debug, -vvv: trace)
-h, --help        # Print help
-V, --version     # Print version

# Available commands:
list-methods      # List all available RPC methods
list-method-infos # List information about all available RPC methods
get-method-info   # Get information about a specific RPC method
interactive       # Enter interactive mode
rpc               # Call a specific RPC method

# Examples:
edamame_cli list-methods
edamame_cli get-method-info <METHOD>
edamame_cli list-method-infos
edamame_cli rpc <METHOD> '[JSON_ARGS_ARRAY]'     # JSON arguments
edamame_cli rpc <METHOD> '[JSON_ARGS_ARRAY]' --pretty  # Pretty-print JSON response
edamame_cli interactive                         # Enter interactive shell mode
```

## RPC Command

The `rpc` command allows calling specific methods with JSON arguments:

```bash
edamame_cli rpc <METHOD> '[JSON_ARGS_ARRAY]'
```

### Options

- `--pretty` - Format the JSON response with proper indentation and without escape characters

### Who is answered

`edamame_cli` talks to the EDAMAME service of the same computer. When that service is the daemon of EDAMAME Posture and runs as root (SYSTEM on Windows), it answers root and the administrators of the computer only, from version 2.4.3 on: run `sudo edamame_cli …`, or be a member of the `sudo`, `wheel` or `admin` group; on Windows, open the window with "Run as administrator". When the service is the EDAMAME Security app (macOS, Windows), it answers the account that runs the app, root, and on Windows an elevated administrator. Any other account can read the version and the score.

### Usage statistics

`edamame_cli` sends EDAMAME usage statistics (which features are used), and no crash reports. From version 2.4.3, `EDAMAME_USAGE_STATISTICS=off` in the environment turns them off for the command, whatever the command: `sudo EDAMAME_USAGE_STATISTICS=off edamame_cli rpc get_score`. It changes nothing in the service that answers: `edamame_cli rpc get_usage_and_crash_reports` shows what that service sends and who decided it, and `edamame_cli rpc set_analytics_enabled '[false]'` and `edamame_cli rpc set_crash_reports_enabled '[false]'` turn it off there.

## EDAMAME Ecosystem

This CLI tool is part of the broader EDAMAME security ecosystem:

- **EDAMAME Core**: The core implementation used by all EDAMAME components (closed source). See **[EDAMAME Core API](https://github.com/edamametechnologies/edamame_core_api)** for public API documentation
- **[EDAMAME Core API](https://github.com/edamametechnologies/edamame_core_api)**: Public API documentation for EDAMAME Core -- architecture, 150+ RPC methods, event system, gRPC and MCP interfaces
- **[EDAMAME Security](https://github.com/edamametechnologies/edamame_security)**: Desktop/mobile security application with full UI and enhanced capabilities (closed source)
- **[EDAMAME Foundation](https://github.com/edamametechnologies/edamame_foundation)**: Foundation library providing security assessment functionality
- **[EDAMAME Posture](https://github.com/edamametechnologies/edamame_posture_cli)**: CLI tool for security posture assessment and remediation
- **[EDAMAME Helper](https://github.com/edamametechnologies/edamame_helper)**: Helper application for executing privileged security checks
- **[EDAMAME CLI](https://github.com/edamametechnologies/edamame_cli)**: Interface to EDAMAME core services
- **[EDAMAME Posture GitHub Action](https://github.com/edamametechnologies/edamame_posture_action)**: CI/CD integration to enforce posture and network controls
- **[EDAMAME Posture GitLab Action](https://gitlab.com/edamametechnologies/edamame_posture_action)**: CI/CD integration to enforce posture and network controls
- **[Threat Models](https://github.com/edamametechnologies/threatmodels)**: Threat model definitions used throughout the system
- **[EDAMAME Hub](https://hub.edamame.tech)**: Web portal for centralized management when using these components in team environments

## License

The source code of EDAMAME CLI is licensed under the [Apache License 2.0](LICENSE). The distributed binaries also contain the EDAMAME core, which is distributed under [EDAMAME's terms](https://www.edamame.tech/terms-of-service/terms-of-service).
