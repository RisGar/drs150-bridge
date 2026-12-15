{
  description = "Canon DR-S150 → eSCL/AirScan bridge (Objective-C engine + Rust shim/server)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      rust-overlay,
    }:
    let
      systems = [ "aarch64-darwin" ];
      forAllSystems =
        f:
        nixpkgs.lib.genAttrs systems (
          system:
          f (
            import nixpkgs {
              inherit system;
              overlays = [ (import rust-overlay) ];
            }
          )
        );

      mkRust =
        pkgs:
        pkgs.rust-bin.stable.latest.default.override {
          # Canon's driver is x86_64-only
          targets = [ "x86_64-apple-darwin" ];
        };

    in
    {
      packages = forAllSystems (
        pkgs:
        let
          rust = mkRust pkgs;
          rustPlatform = pkgs.makeRustPlatform {
            cargo = rust;
            rustc = rust;
          };
          bridge = pkgs.callPackage ./. {
            inherit rustPlatform;
          };
        in
        {
          inherit (bridge)
            dsmshim
            escl-server
            drs150scan
            default
            ;
        }
      );

      homeModules = {
        drs150-bridge = import ./nix/module.nix;
        default = self.homeModules.drs150-bridge;
      };

      devShells = forAllSystems (
        pkgs:
        let
          rust = mkRust pkgs;
        in
        {
          default = pkgs.mkShell {
            packages = [
              rust
              pkgs.clang
              pkgs.jq
              pkgs.curl
            ];
            shellHook = ''
              echo "DR-S150 bridge — cargo $(cargo --version | cut -d' ' -f2)"
              echo "  build:  nix build .#default"
              echo "  test:   (cd rust/shim && cargo test) && (cd rust/escl-server && cargo test)"
              echo "  deploy: home-manager services.drs150-bridge.enable = true"
            '';
          };
        }
      );
      formatter = forAllSystems (pkgs: pkgs.nixpkgs-fmt);
    };
}
