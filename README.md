# dubpin 📌

Upgrades your DUB dependencies and pins them to exact versions, like
[pinact](https://github.com/suzuki-shunsuke/pinact) but for D.

```
$ dubpin
dub.sdl
  ddcurl         ~>0.9.0 -> ==0.9.4  (1.0.0 with --major)
  silly          ==1.1.1    up to date
  unit-threaded  2.1.0   -> ==2.2.6
```

`~>1.0.0`, `>=1.0.0`, and plain `1.0.0` all become `==X.Y.Z`. Builds stay
reproducible even if you ignore `dub.selections.json`, which we totally
understand.

- Works on `dub.json`, `dub.sdl`, and `package.json`.
- Edits recipes in place, so comments and formatting survive.
- Upgrades `repository` commits: tagged commits move to the newest version tag,
  untagged ones to the tip of the default branch. Needs `git` in PATH, skipped
  with a warning otherwise.
- Converts between registry versions and repository commits with `--to-commit`
  and `--to-version`. Anything that can't be converted keeps its form, with a
  warning.
- Leaves path and local subpackage dependencies alone.
- Never downgrades unless you pass `--allow-downgrades`.
- Uses the highest stable release from <https://code.dlang.org> in the same
  series (same major, or same minor below 1.0.0). Pass `--major` to cross into
  breaking releases and `--pre` to allow pre-releases.

## Build

```sh
dub build              # loads libcurl at runtime
dub build -c static    # links libcurl
```

## Usage

```sh
dubpin                    # upgrade ./dub.{json,sdl}
dubpin -n                 # dry run
dubpin -c                 # CI: exit 1 if anything is unpinned or outdated
dubpin -p                 # pin only, no upgrades, no network
dubpin -m                 # also take breaking (major) upgrades
dubpin -s                 # also do subpackage folders one level down
dubpin -x vibe-d ../lib   # skip vibe-d, run on another project
dubpin --to-commit -o silly  # pin silly to the commit of its release
dubpin --to-version -p    # commits back to versions, no upgrades
```

| Option | |
|---|---|
| `-n`, `--dry-run` | Show changes without writing |
| `-c`, `--check` | Show changes, exit 1 if any (implies `-n`) |
| `-p`, `--pin-only` | Pin from `dub.selections.json` or the constraint itself |
| `-m`, `--major` | Allow upgrades across major versions |
| `--pre` | Allow pre-release versions |
| `-o`, `--only PKG` | Only process this package (repeatable) |
| `-x`, `--exclude PKG` | Skip this package (repeatable) |
| `-s`, `--subpackages` | Also process subpackage folders one level down |
| `--to-commit` | Turn registry versions into repository commits |
| `--to-version` | Turn repository commits into registry versions, if released there |
| `--allow-downgrades` | Allow pinning older than the current constraint |
| `--registry URL` | Registry URL (default: `https://code.dlang.org`) |
| `-v`, `--verbose` | Log HTTP requests and git commands to stderr |

Exit codes: `0` ok, `1` errors or pending changes with `-c`, `2` bad options.

NOTE: A commit in your recipe silently overrides the version ranges other
packages ask for, even incompatible ones (seen with DUB 1.39).
Conversions always use the registry, even with `-p`.

## License

MIT-0
