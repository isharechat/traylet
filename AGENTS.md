# Traylet

Run before finishing any change:

```sh
scripts/dev/swift-local.sh build
scripts/dev/swift-local.sh test --no-parallel --skip EditingColorWellTests
python3 -m unittest discover -s Tests/TrayletToolingTests
python3 scripts/dev/repo-lint.py
```
