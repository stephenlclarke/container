## Steps to reproduce
Run the main Sonar workflow at 504b2c90 and inspect the unresolved findings after analysis.

## Problem description
The quality gate passes but the zero-issues check fails on 47 findings across 19 Swift files. Fix the source and preserve guest paths, wire contracts and existing behaviour. Keep both the quality gate and the zero-issues check enabled. Verify the new main revision using the dedicated Mac and locked dependencies.

## Environment
Container fork on macOS arm64, Xcode 27.3. [Failing check](https://github.com/stephenlclarke/container/actions/runs/52018663450).

## Follow-up

Main ea2ca1b8 cleared all 47 issues. Changed-line coverage reached 79.2% on main after 83.6% on #317. Cover the cluster progress setup on both terminal and redirected output, then verify the 80% gate on main.
