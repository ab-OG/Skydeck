# Launch checklist status

Updated 2026-12-21 for Skydeck 1.0.0. The kit's checklist is the source; this records what was actually done.

## Prepared

- [x] Public README (refreshed with download, model and limitation sections)
- [x] Draft release notes filled with verified facts (`RELEASE-NOTES-DRAFT.md`)
- [x] Demo recording plan (see the kit's `demo-plan.md`; not recorded yet)
- [x] Social preview, brand mark and illustrative teaser in `docs/launch/`
- [x] Announcement copy updated with the repository and release links
- [x] Installation guide for the downloadable app (`docs/INSTALL.md`)
- [x] Release build, tests and signature verified on the build machine

## Evidence

- `swift test`: 109 tests in 12 suites pass (Swift 6.4.4, Xcode 27.3, macOS 27.2.1, Apple Silicon).
- `swift build -c release`: succeeds.
- `codesign --verify --deep --strict dist/Skydeck.app`: valid, signed with the project's local certificate (not notarized).
- `dist/Skydeck.app --doctor`: passes on the build machine.
- Release archive: `Skydeck-1.0.0-macos-arm64.zip`, 768 KB, SHA-256 `bfd086f08b85433ca418b039d7d70b1d55a67035a7c986bd80acf63d321d6386`.

## Still open before publication

- [ ] Owner approval of the release contents and version.
- [ ] Publish the GitHub release and the downloadable archive (not done deliberately).
- [ ] Record the real demo (needs a human voice and an interactive screen) and add its link.
- [ ] Verify installation and one representative task on a fresh Mac.
- [ ] Decide whether to distribute a notarized build (an Apple Developer ID is required; the current build is self-signed).
- [ ] Set the GitHub social preview image in the repository settings (not available through the API).
