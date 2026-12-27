{
  description = "nim-shm-gset plus the pinned formal / weak-memory verification toolchain its verification obligations require";

  # PINNED, deliberately. This repo's product is verification EVIDENCE, so the
  # tools that produce it must not be resolved through the mutable system flake
  # registry (`nix shell nixpkgs#...`), which points at whatever the machine
  # happened to sync last. This revision is the one every verification result
  # currently recorded in verification/README.md was produced against.
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/0c88e1f2bdb93d5999019e99cb0e61e1fe2af4c5";

  # SECOND pin, for ONE package. Nidhugg refuses to even OFFER its ARM memory
  # model when built against LLVM >= 16, and the primary pin above has dropped
  # llvmPackages_14/15/16 as "unmaintained and obsolete"; this revision still
  # carries LLVM 15. It is a pin, not a registry lookup, so the reproducibility
  # property is unchanged.
  #
  # Honest footnote: this buys less than hoped. With --arm SELECTABLE, Nidhugg
  # then rejects the C11 cores anyway — its ARM/POWER trace builders do not
  # support read-modify-writes, and the cores' arena bump and slot CAS are both
  # RMWs. Nidhugg contributes --sc/--tso/--pso corroboration; the ARMv8 coverage
  # comes from herd7 (verification/litmus/arch) and GenMC/RC11. The pin is kept
  # so the ARM leg is a one-line retry when upstream lifts that restriction,
  # rather than a re-packaging job.
  inputs.nixpkgs-llvm15.url = "github:NixOS/nixpkgs/ac62194c3917d5f474c1a844b6fd6da2db95077d";

  # The repo's pre-commit hooks (see `preCommit` below).
  inputs.git-hooks.url = "github:cachix/git-hooks.nix";
  inputs.git-hooks.inputs.nixpkgs.follows = "nixpkgs";

  outputs =
    {
      self,
      nixpkgs,
      nixpkgs-llvm15,
      git-hooks,
    }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "x86_64-darwin"
        "aarch64-darwin"
      ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f system);
      pkgsFor = system: nixpkgs.legacyPackages.${system};
    in
    {
      packages = forAllSystems (
        system:
        let
          pkgs = pkgsFor system;
          pkgs15 = nixpkgs-llvm15.legacyPackages.${system};
          crossPkgs = pkgs.pkgsCross.aarch64-multiplatform;
        in
        {
          # Weak-memory / stateless model checkers that nixpkgs does not carry.
          herdtools7 = pkgs.callPackage ./nix/herdtools7.nix { };
          genmc = pkgs.callPackage ./nix/genmc.nix { };
          cdschecker = pkgs.callPackage ./nix/cdschecker.nix { };

          # Built entirely from the LLVM-15 pin (not just its LLVM), so boost,
          # the C++ stdlib and LLVM all come from one consistent package set.
          nidhugg = pkgs15.callPackage ./nix/nidhugg.nix {
            llvmPackages = pkgs15.llvmPackages_15;
          };

          # The aarch64 cross leg (`just verify-aarch64`). This is a PATH-only
          # environment used with `nix shell`, NOT a devShell, and that is
          # deliberate: any `nix develop` shell exports NIX_CFLAGS_COMPILE with
          # `-isystem <NATIVE glibc>/include` for its own inputs, the cross gcc
          # wrapper honours it, and the cross build then dies on
          #     fatal error: gnu/stubs-32.h: No such file or directory
          # `nix shell` only puts binaries on PATH, which is exactly what the old
          # ad-hoc `nix shell nixpkgs#pkgsCross...` invocation did — the change
          # here is that the toolchain is pinned rather than taken from the
          # machine's flake registry.
          aarch64-cross-env = pkgs.buildEnv {
            name = "nim-shm-gset-aarch64-cross-env";
            paths = [
              crossPkgs.buildPackages.gcc
              crossPkgs.glibc
              pkgs.qemu # qemu-aarch64 (user mode)
              pkgs.file # the runner reports what it produced
            ];
            ignoreCollisions = true;
          };
        }
      );

      devShells = forAllSystems (
        system:
        let
          pkgs = pkgsFor system;
          self' = self.packages.${system};

          # Model checkers that are only expected to build on Linux.
          modelCheckers = [
            self'.herdtools7
          ]
          ++ pkgs.lib.optionals pkgs.stdenv.hostPlatform.isLinux [
            self'.genmc
            self'.nidhugg
            self'.cdschecker
          ];

          # The committed `.pre-commit-config.yaml` is what the pre-commit hook
          # runs, with the flake's pre-commit: the flake provides the tools, the
          # committed config provides the rules. git-hooks.nix's own installer
          # refuses to replace a committed config and then installs nothing.
          installGitHooks = ''
            bash ${./scripts/install-git-hooks.sh} ${pkgs.lib.getExe preCommit.config.package} || exit $?
          '';
          # The hooks are installed into
          # `git rev-parse --show-toplevel` of the directory the shell is entered
          # from, so `nix develop /path/to/<this repo>` run inside another checkout
          # would plant this repository's hooks there. `ownRepoOnly` runs a snippet
          # only when that toplevel is this repository, recognised by a `flake.nix`
          # identical to the one this shell was evaluated from; anything it cannot
          # establish counts as another repository, so it fails safe.
          # tests/test_dev_shell_writes_nothing_elsewhere.sh
          ownRepoOnly = script: ''
            _own_repo_root="$(${pkgs.git}/bin/git rev-parse --show-toplevel 2>/dev/null || true)"
            if [ -n "$_own_repo_root" ] && [ -f "$_own_repo_root/flake.nix" ] \
              && [ "$(${pkgs.coreutils}/bin/sha256sum "$_own_repo_root/flake.nix" | ${pkgs.coreutils}/bin/cut -d' ' -f1)" \
                = "${builtins.hashFile "sha256" ./flake.nix}" ]; then
            ${script}
            # A clone where git-hooks.nix's own installer once ran keeps its RELATIVE
            # core.hooksPath `.git/hooks`, in the config every worktree shares. A linked
            # worktree cannot resolve it (there `.git` is a file), so git silently runs
            # no hooks there. Point it at the common hooks directory instead.
            if [ "$(${pkgs.git}/bin/git config --local --get core.hooksPath 2>/dev/null)" = .git/hooks ]; then
              ${pkgs.git}/bin/git config --local core.hooksPath "$(${pkgs.git}/bin/git rev-parse --path-format=absolute --git-common-dir)/hooks"
            fi
            # `pre-commit install` (and git-hooks.nix's installer, where it once ran)
            # moves each Reprobuild hook dispatcher aside to `<hook>.legacy` and puts
            # its shim in the slot, so the managed hook (for pre-push, the publication
            # gate) runs only by accident. Put the dispatcher back and chain the shim as
            # `<hook>.repro-local`, which the dispatcher runs: the layout
            # `repro hooks ensure --vcs` produces.
            _hooks="$(${pkgs.git}/bin/git rev-parse --path-format=absolute --git-path hooks 2>/dev/null || true)"
            for _legacy in "$_hooks"/*.legacy; do
              [ -f "$_legacy" ] && grep -q 'reprobuild hook dispatcher' "$_legacy" || continue
              _slot="''${_legacy%.legacy}"
              if [ -f "$_slot" ] && grep -q 'reprobuild hook dispatcher' "$_slot"; then
                rm -f "$_legacy"
              elif [ ! -e "$_slot" ] || grep -Eq '^# File generated by (pre-commit|prek)' "$_slot"; then
                if [ -f "$_slot.repro-local" ] && ! grep -Eq '^# File generated by (pre-commit|prek)' "$_slot.repro-local"; then
                  echo "git-hooks: $_slot.repro-local is your own hook; run 'repro hooks ensure --vcs' to reconcile." >&2
                  continue
                fi
                if [ -e "$_slot" ]; then mv -f "$_slot" "$_slot.repro-local"; fi
                mv -f "$_legacy" "$_slot"
              else
                echo "git-hooks: $_slot is not a pre-commit shim; run 'repro hooks ensure --vcs' to reconcile." >&2
              fi
            done
            unset _hooks _legacy _slot
            fi
            unset _own_repo_root
          '';

          # git-hooks.nix supplies tools for the committed hook configuration.
          # Run it through the installed hook or with
          # `nix develop .#pre-commit --command prek run --all-files`.
          # This flake exports no checks output.
          preCommit = git-hooks.lib.${system}.run {
            src = ./.;
            hooks = {
              check-added-large-files.enable = true;
              check-merge-conflicts.enable = true;
            };
          };
        in
        {
          # gcc15Stdenv, not the pin's default gcc14. LOAD-BEARING: `just
          # verify-core` builds the reset core with -fsanitize=thread, and
          # gcc 14's bundled TSAN runtime dies on this kernel's address-space
          # layout with
          #     FATAL: ThreadSanitizer: unexpected memory mapping 0x...
          # before running a single iteration. gcc 15's runtime handles it. The
          # workspace's ambient toolchain is also gcc 15, so this keeps the
          # flake and the ambient shell producing the same result rather than
          # the flake silently losing the TSAN leg of verification obligation
          # (g) (README "Verification obligations").
          default =
            (pkgs.mkShell.override {
              stdenv = if pkgs.stdenv.hostPlatform.isLinux then pkgs.gcc15Stdenv else pkgs.stdenv;
            })
              {
                name = "nim-shm-gset-verification";

                packages = [
                  # Build + functional suite. Same Nim VERSION (2.2.4) the
                  # workspace shell provides, from the pinned nixpkgs.
                  pkgs.nim
                  # nimble is a SEPARATE derivation: nixpkgs' `nim` is a wrapper
                  # that ships nim, nimsuggest, nimpretty, nimgrep and testament,
                  # but NOT nimble. This repo has two test runners — the Justfile
                  # `test` recipe and the `test` task in shm_gset.nimble — and the
                  # repo's own rule is that a required test must not be
                  # reachable from one runner only. That rule could not be CHECKED
                  # here: nimble was in neither the workspace shell nor this flake,
                  # so `nimble test` exited 127 and the nimble task had only ever
                  # been reviewed by reading it. It is in the shell now so the two
                  # runners can actually be reconciled by running them.
                  pkgs.nimble
                  pkgs.just
                  pkgs.pkg-config
                  # Mutation builders and the GenMC failure classifier must
                  # also work when no interpreter is inherited from the host.
                  pkgs.perl

                  # Formal tier, verification obligation (a).
                  pkgs.tlaplus # tlc, tlasany, pcal

                ]
                ++ pkgs.lib.optionals pkgs.stdenv.hostPlatform.isLinux [
                  pkgs.valgrind
                  pkgs.rr
                ]
                ++ modelCheckers;

                # Only when a human is looking. `just verify-*` runs every recipe
                # line through `nix develop --command`, and an unconditional banner
                # would bury the actual verification output under six copies of
                # itself.
                shellHook = ''
                  ${ownRepoOnly installGitHooks}
                  if [ -t 1 ]; then
                    echo "nim-shm-gset verification shell (pinned)"
                    for t in tlc herd7 genmc nidhugg cdschecker; do
                      printf '  %-11s %s\n' "$t" \
                        "$(command -v "$t" >/dev/null && echo yes || echo MISSING)"
                    done
                  fi
                '';
              };

          # Just the hooks, for CI's shared lint workflow: the default shell
          # above builds the model checkers, which a hook run never needs.
          pre-commit = pkgs.mkShell {
            packages = [ pkgs.prek ] ++ preCommit.enabledPackages;
            shellHook = ownRepoOnly installGitHooks;
          };
        }
      );

      formatter = forAllSystems (system: (pkgsFor system).nixfmt-rfc-style);
    };
}
