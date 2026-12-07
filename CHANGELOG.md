# Changelog

## [0.1.2](https://github.com/roaur/forge-cp/compare/forge-cp-v0.1.1...forge-cp-v0.1.2) (2026-12-07)


### Bug Fixes

* **cache:** preserve last good board on scope, empty, or no-project responses ([d309be1](https://github.com/roaur/forge-cp/commit/d309be10a962068381b40ff26647ba9301660950))
* **cache:** preserve last good board on scope, empty, or no-project responses ([306561a](https://github.com/roaur/forge-cp/commit/306561a0e0360e603e16ffd665b5beefd37ffd2d))
* **github,core:** ignore release-please PRs and Done/CLOSED cross-refs ([aae0c64](https://github.com/roaur/forge-cp/commit/aae0c64b7dad2d28029ecea42fcee7b70f857ae9))
* **github,core:** ignore release-please PRs and Done/CLOSED cross-refs ([2efeafe](https://github.com/roaur/forge-cp/commit/2efeafe207ef068ec0e68c8100ae80dff0c749c5))
* **pane,compose,inspect,ui:** stop right-pane quit/compose duplicating the board ([60886e4](https://github.com/roaur/forge-cp/commit/60886e4a5f88f3a604af5e079635d9ae5ef5ea98))
* **pane,compose:** stop right-pane quit and compose from duplicating the board ([#37](https://github.com/roaur/forge-cp/issues/37)) ([2c46755](https://github.com/roaur/forge-cp/commit/2c46755dfeb7b2710c3bec780bdf83a2c03b3e69))
* **ui,inspect:** restore [[ and ]] same-level section and heading navigation ([55874c5](https://github.com/roaur/forge-cp/commit/55874c527faae0d62eb999788636b6d0817b3d62))
* **ui,inspect:** restore [[ and ]] same-level section and heading navigation ([67998ff](https://github.com/roaur/forge-cp/commit/67998ff71973a8f0a8cf649d5e9a44ff52a6a818))


### Documentation

* land ticket workflow, agent-target contract & ADR for multi-target dispatch ([63fa357](https://github.com/roaur/forge-cp/commit/63fa357ac39391df6e2c95f868e218b7d1bb95ea))
* land ticket workflow, agent-target contract & ADR for multi-target dispatch ([9bd7614](https://github.com/roaur/forge-cp/commit/9bd7614a9ba663504a0382b9d42eabde62d8c61d))
* require agents to move picked-up tickets to "In progress" ([8e50fda](https://github.com/roaur/forge-cp/commit/8e50fda182f72a60f17e48bf1bbe3e3bf36921aa))
* update AGENTS.md and README.md for agy-state and triage modules ([9d7cec2](https://github.com/roaur/forge-cp/commit/9d7cec2f836823c5377290c21937f873242a057f))
* update AGENTS.md and README.md for commands module ([a39ee21](https://github.com/roaur/forge-cp/commit/a39ee21eec845e62cfada3ec284c995fbe5e96c8))


### Code Refactoring

* **agy-state,triage:** extract forge-cp-agy-state.el and forge-cp-triage.el ([f3f24f3](https://github.com/roaur/forge-cp/commit/f3f24f36d3e3ab76e81e632b44e3971a15ad493e))
* **commands,ui:** split forge-cp-commands.el from renderer and remove feature callbacks ([2fa2606](https://github.com/roaur/forge-cp/commit/2fa260664276f95ea2638c5d228c179a710a4723))
* **commands,ui:** split forge-cp-commands.el out of forge-cp-ui.el ([66d181e](https://github.com/roaur/forge-cp/commit/66d181e1855676be9f3aebb6f44ad41573b5c546))
* extract forge-cp-agy-state.el and forge-cp-triage.el ([0eea455](https://github.com/roaur/forge-cp/commit/0eea45545e334f0b59646d47ada844543d1297fc))

## [0.1.1](https://github.com/roaur/forge-cp/compare/forge-cp-v0.1.0...forge-cp-v0.1.1) (2026-12-06)


### Features

* add GitHub Project v2 write mutations and in-place issue triage ([810c39d](https://github.com/roaur/forge-cp/commit/810c39df81dd4d94e787333b63656b23e1a829f9))
* **agy:** add refine/goal modes and parallel batch fleet dispatch ([869a942](https://github.com/roaur/forge-cp/commit/869a942b1d500720432a2510b29028cfc4551781))
* auto-add newly created issues to Project v2 in Backlog ([9d392b2](https://github.com/roaur/forge-cp/commit/9d392b29906f5dd062860f93254fd4a1bb1f2687))
* auto-add newly created issues to Project v2 in Backlog ([e038f05](https://github.com/roaur/forge-cp/commit/e038f051c70d1e290cec38547cb2ae1eef226320))
* **capture:** add global contextual issue capture and hl-todo annotation ([2cfd310](https://github.com/roaur/forge-cp/commit/2cfd3103a47e41fd7d9048805281094f41f9e159))
* **doom:** add modeline radar, dashboard widget, Marginalia/Embark, and workspace jump ([c810f19](https://github.com/roaur/forge-cp/commit/c810f19a93d3e7ad377cd58b2c901514ed88ba85))
* **forge-cp:** add KPI filters, Tier-2 details, inspector, and Antigravity dispatch ([46d68e3](https://github.com/roaur/forge-cp/commit/46d68e3a3ea4b0ad2b8f285dc21ae4525803c369))
* **forge-cp:** open and keep forge-cp in a dedicated Doom workspace ([47ccc8a](https://github.com/roaur/forge-cp/commit/47ccc8a9c22688c8ca67ce0813e65ddf8351d583))
* increase board legibility, repo color coding, and repo grouping ([69109cc](https://github.com/roaur/forge-cp/commit/69109ccada828c5576d767ac2ed37784e56eb24b))
* increase board legibility, repo color coding, and repo grouping ([c8b9480](https://github.com/roaur/forge-cp/commit/c8b9480449fa4fcc0259ec3a6c4a130d33f63e0d)), closes [#11](https://github.com/roaur/forge-cp/issues/11)
* organize control plane by Repo -&gt; Issue -&gt; Worktrees ([28af87f](https://github.com/roaur/forge-cp/commit/28af87f2aed7b481e4df20fcba4df921e84a0131))
* organize control plane by Repo -&gt; Issue -&gt; Worktrees by default ([7d04787](https://github.com/roaur/forge-cp/commit/7d04787f11c4d99db1bb41e1c498ed4a84c2cbe0)), closes [#12](https://github.com/roaur/forge-cp/issues/12)
* Phase 1a — GitHub Project v2 write mutations & in-place issue triage ([4e29459](https://github.com/roaur/forge-cp/commit/4e29459552ae1d098a3ec8bca6c8e4c93adbfdb1))
* Phase 1b — global contextual issue capture & Todo KPI slice ([fc117d4](https://github.com/roaur/forge-cp/commit/fc117d4f848eb2bc5a90ada7c989168a74c89d7a))
* Phase 4 — Doom Emacs ergonomics & batch parallel fleet kickoff ([dbd8c3b](https://github.com/roaur/forge-cp/commit/dbd8c3be785f899fa72d3828dd21d2ad364d5bb4))
* **ui,inspect:** declutter headers, add composable filters, and fix evil-snipe s/S ([c34a76e](https://github.com/roaur/forge-cp/commit/c34a76ec2fa913dea3c675e70c821919d3e3fc63))
* **ui:** add Evil navigation polish and Magit-style Todo row marking ([8054971](https://github.com/roaur/forge-cp/commit/80549717bba037d0ce5f7b8f4ce90fe7b4830f1b))
* **ui:** add Todo KPI filter slice and capture keybindings ([1c62fc6](https://github.com/roaur/forge-cp/commit/1c62fc696bb7a2a5f52749b780dce3e23febd8ae))


### Bug Fixes

* **core,ui:** surface started backlog tickets in active and auto-transition ([f5febca](https://github.com/roaur/forge-cp/commit/f5febca9fddb7f2aea9314037890b413fa735e87))
* **core:** do not resurrect Done tickets for no-PR local branches ([fd63447](https://github.com/roaur/forge-cp/commit/fd63447c9e54a4d6b0dfbf0345b4c48677b30f4e))
* **doom:** align and bound minibuffer issue picker formatting ([504c480](https://github.com/roaur/forge-cp/commit/504c480546b44f7f0fe7cf48eb273fb3e780b0e1))
* scope Antigravity dispatch worktree lookup to target repo and CR branch ([ec04c66](https://github.com/roaur/forge-cp/commit/ec04c6607b803ce03f2ab3498a5c7ce39a124627)), closes [#9](https://github.com/roaur/forge-cp/issues/9)
* scope Antigravity dispatch worktree lookup to target repo and CR… ([91c7d27](https://github.com/roaur/forge-cp/commit/91c7d2714f2e5d59d5db37d7cb553deb21b304a1))
* scope gh-N/ and issue-N/ branches to their own repo ([5b88ef0](https://github.com/roaur/forge-cp/commit/5b88ef0a9c1a5cdb9f31d21b28fc82376e72383a))
* **ui:** use ]! and [! for attention navigation to preserve global [/] prefixes ([9724aca](https://github.com/roaur/forge-cp/commit/9724aca816c62da693e750a5d62dd4d3a329754f))
* **ui:** use ]! and [! for attention navigation to preserve global [/] prefixes ([9b102b8](https://github.com/roaur/forge-cp/commit/9b102b80d6985e303298e31b8b5bfb54837193c3))


### Documentation

* add AGENTS.md codebase index ([17cccf6](https://github.com/roaur/forge-cp/commit/17cccf604a60b762ff0167a62f131f7863fc62bc))
* add AGENTS.md codebase index and fix CI/Makefile module drift ([b666034](https://github.com/roaur/forge-cp/commit/b666034b4f0d80da4f41d905e254578db934e262))
* **agents:** document per-module ERT test map and single-file runs ([a3624fa](https://github.com/roaur/forge-cp/commit/a3624fa714b571d1cc7f38b889452702fe27d412))
* **readme:** add architecture/workflow diagrams and Phase 1b docs ([15d2c44](https://github.com/roaur/forge-cp/commit/15d2c44cf8c98a35b8fb4f7d0f0da710bb1a3d05))
* **readme:** document composable / filter menu, shortcuts, and ? help menus ([f09cf43](https://github.com/roaur/forge-cp/commit/f09cf43b412bd3345a673ae8359b06ce405df010))
* **readme:** document Phase 4 Doom ergonomics and batch fleet dispatch ([9a3746b](https://github.com/roaur/forge-cp/commit/9a3746be823b40030479e6616849fda24d43f1ad))


### Continuous Integration

* add release-please and semantic PR workflows ([91406c4](https://github.com/roaur/forge-cp/commit/91406c43c333c35184d141928afc52b091c158c3))
* wrap Emacs --eval dependency install in progn ([5ab40d9](https://github.com/roaur/forge-cp/commit/5ab40d92e2c94a96160ff5fc1339f402ac93a318))
