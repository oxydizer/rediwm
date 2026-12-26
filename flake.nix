{
  description = "RediWM Wayland desktop";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      systems = [ "x86_64-linux" ];
      forAllSystems = nixpkgs.lib.genAttrs systems;
    in
    {
      packages = forAllSystems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };
          rediwm = pkgs.callPackage ./nix/package.nix { };
        in
        {
          inherit rediwm;
          default = rediwm;
          # Not in `checks`: CI runs it as a job of its own.
          unit-tests = pkgs.callPackage ./nix/unit-tests.nix { inherit rediwm; };
        }
      );

      devShells = forAllSystems (system:
        let pkgs = nixpkgs.legacyPackages.${system}; in {
          shaders = pkgs.mkShellNoCC { packages = with pkgs; [ python3 glslang spirv-tools ]; };
        });

      nixosModules.default = self.nixosModules.rediwm;
      nixosModules.rediwm = { pkgs, lib, ... }: {
        imports = [ ./nix/module.nix ];
        programs.rediwm.package = lib.mkDefault self.packages.${pkgs.stdenv.hostPlatform.system}.rediwm;
      };

      checks = forAllSystems (system: {
        package = self.packages.${system}.rediwm;
        native-compositor = nixpkgs.legacyPackages.${system}.callPackage ./nix/native-check.nix {
          source = self.packages.${system}.rediwm.src;
          inherit (self.packages.${system}.rediwm) version;
          zigDeps = self.packages.${system}.rediwm.zigDeps;
        };
        module = import ./nix/module-check.nix {
          inherit nixpkgs system;
          rediwmModule = self.nixosModules.rediwm;
        };
      });
    };
}
