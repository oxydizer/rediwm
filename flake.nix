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
          classic-capture-fixture = pkgs.callPackage ./nix/classic-capture.nix { inherit rediwm; };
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

      checks = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          nativeChecks = builtins.listToAttrs (
            map (lane: {
              name = "native-compositor-${lane}";
              value = pkgs.callPackage ./nix/native-check.nix {
                inherit lane;
                source = self.packages.${system}.rediwm.src;
                inherit (self.packages.${system}.rediwm) version;
                zigDeps = self.packages.${system}.rediwm.zigDeps;
              };
            }) [ "debug" "release-safe" "gles" "vulkan" ]
          );
        in
        nativeChecks // {
          package = self.packages.${system}.rediwm;
          # Preserve the public aggregate check; CI runs its four inputs on
          # separate runners so one slow compiler cannot time out the suite.
          native-compositor = pkgs.runCommand "rediwm-native-compositor-check" {
            nativeOutputs = builtins.attrValues nativeChecks;
          } ''
            mkdir -p "$out"
            for result in $nativeOutputs; do
              cat "$result/result" >> "$out/result"
            done
          '';
          module = import ./nix/module-check.nix {
            inherit nixpkgs system;
            rediwmModule = self.nixosModules.rediwm;
          };
        }
      );
    };
}
