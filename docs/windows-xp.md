# PasClaw on Windows XP

The full `pasclaw.exe` can be built for 32-bit Windows with Free Pascal,
and that build is made to load on Windows XP: the agent, the gateway and
web UI, every tool, sessions, memory. XP has TCP/IP but its own TLS stops
at 1.0, which model APIs refuse; PasClaw does not use it. HTTPS goes
through OpenSSL (via Indy), which speaks TLS 1.2 on XP like anywhere else.
So unlike [DOS](./dos.md), XP needs no bridge: pasclaw talks to the
provider directly.

> **Status: runs on Windows XP SP2; HTTPS and the agent not yet tried
> there.**
>
> - **Load check:** all 200 functions `pasclaw.exe` imports are in the
>   export tables of the XP SP2 system DLLs (5.1.2600.2180).
> - **Run on XP:** `pasclaw version`, `status` and `doctor` ran on XP in
>   [VirtualXP](https://lrusso.github.io/VirtualXP/VirtualXP.htm), a
>   LiveXP disc in the Halfix emulator. The exe was added to its CD, with a
>   `Run` registry entry to start it at logon.
> - **Console:** the banner rendered and colour turned itself off.
>   `version` and `status` exited 0. `doctor` exited 1, as it should
>   before `onboard`.
> - **Run again on 2026-12-22**, the same way, with the 0.1.7 build that
>   knows it is the XP build (see [Updating](#updating)). `pasclaw
>   version` printed `pasclaw 0.1.7 (fpc 3.2.2 Win32/i386, winxp-x86
>   build)` and exited 0; `status` printed its `build : winxp-x86` line
>   and exited 0; `doctor` exited 1 as before (no workspace yet).
>   `pasclaw update` and `update --check` printed `build: winxp-x86
>   (updates from pasclaw-<version>-winxp-x86.zip)`, could not reach the
>   release list (`github API status=-1`: no TCP/IP on that disc), said
>   how to update by hand, and exited 0. Nothing was downloaded or
>   replaced, so the replace itself has still not run on XP.
> - **Gateway:** that disc has no TCP/IP stack at all (no `TCPIP.SYS`,
>   `AFD.SYS` or `MSWSOCK.DLL`) and no browser, so the gateway cannot
>   listen there and the web UI cannot be opened. `pasclaw gateway` got as
>   far as opening its port and stopped with `cannot listen on
>   127.0.0.1:8088: Socket Error # 10044 -- Socket type not supported.`
>   and exit code 1. On the way it showed two bugs, now fixed: the disc's
>   crypto provider does not load (`CryptAcquireContext` fails with
>   `NTE_BAD_SIGNATURE`), so pasclaw now falls back to `RtlGenRandom`; and
>   a listener that could not be opened was an unhandled-exception dump.
> - **Not tried:** HTTPS (OpenSSL), a running gateway, the web UI in an
>   XP browser, and an agent turn. That needs an XP with networking.
>
> Reports welcome.

![pasclaw version on Windows XP SP2, after ver: "winxp-x86 build", exit code 0](./screenshots/windows-xp.png)

## Download

Each [release](https://github.com/FMXExpress/PasClaw/releases) after v0.1.7
has `pasclaw-<version>-winxp-x86.zip`: this build's `pasclaw.exe`, a
`README.txt` and the licences. The release workflow builds it and runs
[the XP check](#the-xp-check) on it before uploading; it is not run on an
XP machine there, so the status above applies to it as it stands.

It holds no DLLs: see [What goes on the XP machine](#what-goes-on-the-xp-machine).

It is not the main Windows download. `PasClaw-<version>-x86-setup.zip` and
`-x86-portable.zip` are the Delphi build, self-contained, for a newer
Windows. This build never installs them: see [Updating](#updating).

## Updating

This build knows which one it is. That is decided when it is compiled
(Free Pascal, 32-bit x86 Windows), not by the Windows it runs on:

```
C:\pasclaw> pasclaw version
pasclaw 0.2.0 (fpc 3.2.2 Win32/i386, winxp-x86 build)
```

`pasclaw status` has a `build` line and `GET /v1/update` a `build` field
saying the same.

`pasclaw update`, and **Check for updates** in the web UI, update it from
its own asset, `pasclaw-<version>-winxp-x86.zip`, and from nothing else:

- **A newer release with that zip:** it is downloaded and checked against
  the sha256 the release lists, the `pasclaw.exe` inside is put in place of
  the running one, and the one that was there is kept beside it as
  `pasclaw.exe.old` (Windows lets a running exe be renamed). The DLLs and
  your settings are not touched. Restart pasclaw to run the new one. If
  the new exe cannot be put in place, the old one is moved back.
- **A newer release without it** (v0.1.7, or a release whose XP job
  failed): "this release has no Windows XP build
  (pasclaw-<version>-winxp-x86.zip); its other Windows downloads are a
  different build, for a newer Windows, and are not installed over this
  one". Nothing is downloaded. In the web UI that is a line under the
  banner, not an error.
- **No way to ask:** the check is HTTPS, so it needs the OpenSSL DLLs. When
  it fails, the message adds how to update by hand: download the zip on
  another machine and replace `pasclaw.exe`.

The Delphi builds for Windows and the Linux builds update as before.

What has run where: on XP SP2 without a network (the disc above),
`pasclaw update` identified the build and failed at the release list, as
it must there:

![pasclaw update on Windows XP SP2 with no network: the build line, the failed release check, how to update by hand](./screenshots/windows-xp-update.png)

The download and the replace have not run on an XP machine. The asset
choice and the replace, with its failure paths, are tested on Linux
against a stand-in release server (`make test-update-winxp-e2e`), with the
same code the XP build compiles.

## Build

On Linux:

```sh
make xp-toolchain   # once: the i386 cross compiler and the FPC win32 units
make xp             # build/xp/pasclaw.exe
```

`make xp-toolchain` runs `scripts/setup-dos-toolchain.sh --win32`: the same
`ppc386` that `make dos` uses (built from `fpc-source`), plus the 23
win32 unit packages pasclaw needs, unpacked with `innoextract` from the
official FPC 3.2.2 win32 installer and checked against a pinned SHA-256.
It needs `fpc` 3.2.2, `fpc-source`, `curl`, `unzip` and `innoextract`, and
the Lazarus `lazutils` source the Linux build already uses.

## What goes on the XP machine

Put these in one folder:

| File | What |
|---|---|
| `pasclaw.exe` | from the release's `-winxp-x86.zip`, or `build/xp/` |
| `libeay32.dll`, `ssleay32.dll` | OpenSSL **1.0.2**, 32-bit. Needed for HTTPS. Indy loads these two names; OpenSSL 1.1 and 3.x use other names and are not loaded. 1.0.2u does TLS 1.2. |
| `sqlite3.dll` | 32-bit. Needed by memory search and facts, the knowledgebase, session search and the database tools; pasclaw names it when it is missing. |

Get DLL builds that themselves run on XP. Many recent binary builds are
made with toolchains that no longer target it. The release zip ships
neither: PasClaw has no checked source of XP-capable builds of them. The
OpenSSL project publishes source only, and 1.0.2 has had no public fixes
since the end of 2019, so its known flaws stay; sqlite.org publishes a
precompiled 32-bit `sqlite3.dll` (not tried on XP here).

Then, as anywhere: `pasclaw onboard`, then `pasclaw agent` or
`pasclaw gateway`.

## What is different on XP

- **No colour.** XP's console cannot show ANSI colour sequences. At start
  pasclaw asks the console to accept them (Windows 10 and later do) and
  turns colour off when it refuses, so XP gets plain text instead of
  `←[31m`. Windows 7 and 8 behave the same way.
- **No UTF-8 console code page.** XP's console in code page 65001 reports
  characters written for bytes written, which the runtime takes for a
  failed write. On XP pasclaw leaves the code page alone and writes its
  output as UTF-16 with `WriteConsoleW`. Characters the console font
  lacks show as boxes or `?`; Lucida Console covers the box-drawing ones.
- **`CanonicalPath`** (resolving links when checking a path against the
  workspace's restricted folders) uses `GetFinalPathNameByHandleW`, which
  XP lacks. pasclaw looks it up at run time; on XP the check falls back
  to comparing the path as written, as it does on any failure.

## The XP check

```sh
make test-xp   # builds pasclaw.exe for win32, then scripts/check-xp-imports.py
```

`scripts/check-xp-imports.py` reads the exe's PE header and import table
(with `objdump`) and fails when:

- the header asks for a Windows newer than XP (5.1); or
- the exe imports a DLL XP does not have; or
- it imports, at load time, a function added in Vista or later. That would
  stop XP's loader with "entry point not found" before pasclaw runs at all.

A function looked up with `GetProcAddress` is not an import and is fine:
that is how code uses a newer API only where it exists. The list of
post-XP functions is long but not exhaustive, so a pass means "nothing
known to be missing". `make test` runs this check when the win32 toolchain
is installed and skips it otherwise.
