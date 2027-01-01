## I have done the following

- [x] I have searched the existing issues.
- [x] I reproduced the issue on main.

## Steps to reproduce

Run **Prebuilt Binaries** and **SonarQube** on main at `591b75f4` with the current published SDK lock.

## Problem description

[Publication #383](https://github.com/stephenlclarke/container/actions/runs/51996342042) waited for a Mac without creating a tested archive. [The main coverage run](https://github.com/stephenlclarke/container/actions/runs/51996341990) then rejected the hosted toolchain fingerprint before compilation. The dedicated Mac already passed the release and coverage checks with these exact inputs.

Use the matching private runner for the trusted main build and coverage. Keep the pinned toolchain checks, hosted signing, release attestation and verification intact. Reuse the eight published inputs from #312.

## Environment

Apple silicon, Xcode 27.3, GitHub Actions and the dedicated Container Mac.
