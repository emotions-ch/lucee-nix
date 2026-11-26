{ ... }:
{
  projectRootFile = "flake.nix";

  programs = {
    nixpkgs-fmt = {
      enable = true;
    };

    # Enable Haskell formatting with ormolu
    ormolu = {
      enable = true;
      ghcOpts = [ ];
    };
  };

  settings.formatter = {
    nixpkgs-fmt.excludes = [
      "extensions/definitions.nix"
      "lucee/definitions.nix"
      "template/**"
    ];
  };
}
