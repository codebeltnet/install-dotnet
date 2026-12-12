# Stale dnx launcher fixtures

These files are unmodified root `dnx` launchers from official .NET SDK archives. The regression test plants them in the active dotnet root to reproduce the stale launcher left by `actions/setup-dotnet` (`SkipNonVersionedFiles`/`--skip-non-versioned-files`).

| Fixture | Source archive (SHA512 verified against the official `releases.json`) | SHA256 | Defect |
| --- | --- | --- | --- |
| `sdk-10.0.405-win-x64/dnx.cmd` | `dotnet-sdk-10.0.405-win-x64.zip` | `d0c33474aea4622ff27652aa5b825af1267941209e43671b74ca5fe599789ae5` | Ends with `endlocal`, so a failing tool reports exit code 0 |
| `sdk-10.0.116-linux-x64/dnx` | `dotnet-sdk-10.0.116-linux-x64.tar.gz` | `86d8fd92c19ec8338fa50293095d20b47991390fdd3aba083e37eac7c7c12407` | Runs `dotnet dnx` through the muxer, so a consumer `global.json` pin breaks it |

`.gitattributes` marks this folder `-text` so the files keep their original line endings.
