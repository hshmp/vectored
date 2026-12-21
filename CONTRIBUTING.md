# Contributing

Thank you for helping make Vectored better.

## Licensing of contributions

Vectored is offered under the GNU AGPL v3 and, separately, under
commercial licenses. So that both stay possible, every contribution needs
this agreement.

By submitting a contribution (code, documentation or anything else) you
agree that:

1. it is your own work, or you have the right to submit it;
2. it is licensed to everyone under the GNU AGPL v3; and
3. you grant the copyright holder of Vectored a perpetual, worldwide,
   non-exclusive, royalty-free and irrevocable license to use, change and
   relicense your contribution under any terms, including commercial
   licenses.

You keep the copyright in your contribution.

## Before you open a pull request

- `dart analyze` reports no issues.
- `dart test` passes, and `dart test -P compiled` when touching worker
  pools or native memory.
- Commit messages are one semantic line, such as `feat: ...` or `fix: ...`.
