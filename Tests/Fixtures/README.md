# Test fixtures

Fixtures must not contain absolute paths to anyone's home folder. Use relative media
paths resolved against the fixture's folder. A `.githooks/pre-commit` hook blocks
commits that add `$HOME` paths.
