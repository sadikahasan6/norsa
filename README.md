<img src="extension/vsc-ext/logo.png" alt="Norsa logo" width="64">


# Norsa 🌿️

Norsa is a web framework for building web applications.


## Requirements

- Zig 0.17.1 or later

## Build

```sh
zig build
```

## Create a project

Add `zig-out/bin` to your `PATH`, then run:

```sh
mkdir my-site && cd my-site
ns init
ns dev
```

The development server runs at `http://127.0.0.1:8080` by default. Set `PORT` in `.env` to change the port.

Show the installed Norsa version with:

```sh
ns version
```

## Tests

```sh
zig build test
```
