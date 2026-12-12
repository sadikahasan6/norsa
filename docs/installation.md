<!-- Generated from site/src/pages/docs/installation/page.nsn by scripts/docs-to-text.py. Do not edit by hand. -->

# Installation

Norsa needs Zig 0.17.1 or later to build the CLI and your app. The apps it produces need nothing at runtime — not even Zig.

## 1. Install the CLI

One command downloads `ns` and puts it on your PATH. It needs no Zig, no npm and no root.

On Windows, run the command in PowerShell. Check the install with `ns version`.
Windows Smart App Control If Windows blocks `ns.exe` with "An Application Control policy has blocked this file", Smart App Control is in enforcement mode and the binary is unsigned. Disable Smart App Control temporarily in Windows Security > App & browser control > Smart App Control settings, run `ns`, then turn it back on. Release builds of Norsa are signed when a certificate is available. Keep the CLI up to date `ns upgrade` reads the newest release from the Norsa site. When that release is newer than your copy, it downloads and installs it, then prints the old and new version. When your copy is current, it says so and changes nothing. For releases: raise the version in `build.zig.zon` and in `site/public/version` together. `ns upgrade` compares against `site/public/version`.

## 2. Or build the CLI from source

From the framework checkout:

```
git clone https://codeberg.org/sadikahasan6/Norsa.git
cd Norsa
zig build
export PATH="$PWD/zig-out/bin:$PATH"
ns version
```

On Windows, add `zig-out\bin` to your PATH instead. The CLI is one executable: `ns.exe`.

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
│       ├── shad-norsa/
│       └── tabler-icons v3.51.0/
└── dist/          # after ns build
```

## 4. Configure the environment

The generated `.env` documents every setting. All variables are optional; exported environment variables win over the file.

```
PORT=8080
# HOST=127.0.0.1
# STUDIO_PORT=4983

# SQLite — created on first use, always under db/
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
