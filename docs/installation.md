<!-- Generated from site/src/pages/docs/installation/page.nsn by scripts/docs-to-text.py. Do not edit by hand. -->

# Installation

Norsa needs Zig 0.17.1 or later to build the CLI and your app. The apps it produces need nothing at runtime — not even Zig.

## 1. Install the CLI

One command downloads `ns` and puts it on your PATH. It needs no Zig, no npm and no root.

On Windows, run the command in PowerShell. It puts `ns.exe` in `%USERPROFILE%\.norsa\bin` and adds that folder to your PATH. Check the install with `ns version` in a new terminal.

On macOS, the installer clears the quarantine flag, because Gatekeeper refuses an unsigned binary that carries it. A copy you download with a browser keeps the flag: run `xattr -d com.apple.quarantine ~/.norsa/bin/ns` once before the first run.

On FreeBSD, the same one-command installer works and picks the native amd64 or arm64 build. No Linux emulation is involved: the release binaries are cross-compiled with Zig and run directly on FreeBSD.

### Windows: if SmartScreen blocks ns.exe

Windows can stop `ns.exe` the first time you run it. Do these steps in order.

- 1. Allow the downloaded file. PowerShell can mark it as safe:

```
Unblock-File -Path "$env:USERPROFILE\.norsa\bin\ns.exe"
```

- 2. "Windows protected your PC". This is SmartScreen. Press `More info`, then `Run anyway`. It asks once for an unsigned file.
- 3. "An Application Control policy has blocked this file". Smart App Control is on. Turn it off in Windows Security > App & browser control > Smart App Control, then run `ns version`. Microsoft says a PC that turns Smart App Control off cannot turn it on again without a reset of Windows. Turn it off only if you accept that.
- 4. Still blocked? Use build from source, or ask your administrator to allow the file. A new release is a new file, so `ns upgrade` can bring the warning back.

Release builds are signed when a certificate is available. An unsigned build has no publisher name, which is why Windows warns.

### Or download the file directly

The installer above is a shell script. If you prefer a file, download the archive for your system. Each archive holds one file: `ns`, or `ns.exe` on Windows.

- System — File

- Linux x64 — [ns-linux-x64.tar.gz](https://sadikahasan6.codeberg.page/norsa/dist/ns-linux-x64.tar.gz)
- Linux arm64 — [ns-linux-arm64.tar.gz](https://sadikahasan6.codeberg.page/norsa/dist/ns-linux-arm64.tar.gz)
- macOS Intel — [ns-darwin-x64.tar.gz](https://sadikahasan6.codeberg.page/norsa/dist/ns-darwin-x64.tar.gz)
- macOS Apple silicon — [ns-darwin-arm64.tar.gz](https://sadikahasan6.codeberg.page/norsa/dist/ns-darwin-arm64.tar.gz)
- FreeBSD x64 — [ns-freebsd-x64.tar.gz](https://sadikahasan6.codeberg.page/norsa/dist/ns-freebsd-x64.tar.gz)
- FreeBSD arm64 — [ns-freebsd-arm64.tar.gz](https://sadikahasan6.codeberg.page/norsa/dist/ns-freebsd-arm64.tar.gz)
- Windows x64 — [ns-windows-x64.zip](https://sadikahasan6.codeberg.page/norsa/dist/ns-windows-x64.zip)
- Windows arm64 — [ns-windows-arm64.zip](https://sadikahasan6.codeberg.page/norsa/dist/ns-windows-arm64.zip)

All files are also listed at [/dist/](https://sadikahasan6.codeberg.page/norsa/dist/). The installer picks the archive for your machine: `windows-arm64` on ARM64 Windows, `windows-x64` otherwise.

#### Linux, macOS, and FreeBSD

```
curl -LO https://sadikahasan6.codeberg.page/norsa/dist/ns-linux-x64.tar.gz
tar -xzf ns-linux-x64.tar.gz
mkdir -p ~/.local/bin
mv ns ~/.local/bin/
chmod +x ~/.local/bin/ns
export PATH="$HOME/.local/bin:$PATH"
ns version
```

Change the file name for arm64, macOS, or FreeBSD. Add the `export` line to `~/.bashrc` or `~/.zshrc` to keep it on the PATH. On macOS, a file saved by a browser needs `xattr -d com.apple.quarantine ~/.local/bin/ns` before it runs.

#### Windows

```
$bin = "$env:USERPROFILE\.norsa\bin"
New-Item -ItemType Directory -Force -Path $bin | Out-Null
Invoke-WebRequest "https://sadikahasan6.codeberg.page/norsa/dist/ns-windows-x64.zip" -OutFile "$env:TEMP\ns.zip"
Expand-Archive "$env:TEMP\ns.zip" -DestinationPath $bin -Force
$userPath = [Environment]::GetEnvironmentVariable("Path", "User")
[Environment]::SetEnvironmentVariable("Path", "$bin;$userPath", "User")
```

Open a new terminal, then run `ns version`. The SmartScreen steps above apply here too.
Keep the CLI up to date `ns upgrade` reads the newest release from the Norsa site. When that release is newer than your copy, it downloads and installs it, then prints the old and new version. When your copy is current, it says so and changes nothing. For releases: raise the version in `build.zig.zon` and in `site/public/version` together. `ns upgrade` compares against `site/public/version`.

## 2. Or build the CLI from source

From the framework checkout:

```
git clone https://codeberg.org/sadikahasan6/Norsa.git
cd Norsa
zig build
export PATH="$PWD/zig-out/bin:$PATH"
ns version
```

On Windows, add `zig-out\bin` to your PATH instead. The CLI is one executable: `ns.exe`. On FreeBSD, install Zig 0.17.1 or later built for FreeBSD first (for example via zigup), then run the same commands.

## 3. Scaffold a project

```
mkdir my-app && cd my-app
ns init
ns dev
```

`ns init` creates a complete, runnable project. It never blocks a scripted shell waiting for a database answer; run `ns init db` later when you need one.

project tree

```
my-app/
├── .env
├── db/
├── public/favicon.svg
├── src/
│   ├── index.html
│   ├── layout.css
│   ├── pages/
│   │   ├── layout.nsn
│   │   ├── page.nsn
│   │   └── error.nsn
│   └── lib/
│       ├── norsa-components/
│       └── tabler-icons v3.51.0/
└── dist/          # after ns build
```

## 4. Configure the environment

The generated `.env` documents every setting. All variables are optional; exported environment variables win over the file.

```
PORT=8080
# HOST=127.0.0.1
# STUDIO_PORT=4983

# SQLite — created on first use, at the DB_DATABASE path
# DB_ENGINE=sqlite
# DB_DATABASE=db/app.db
```

## 5. Build for production

```
ns build              # dist/ bundle
ns build --binary     # dist/ + ./norsa-server
./norsa-server --port 8080
```

The binary is embedded in `ns` when the framework itself is compiled. A project that only needs to deploy can copy `dist/` and `norsa-server` to a machine with no Zig toolchain.
No root .env needed `zig build` in the framework repository never reads `.env`. Only a project directory uses one, to configure its own server.
