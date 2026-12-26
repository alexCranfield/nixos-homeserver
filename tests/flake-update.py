# Unit tests for scripts/flake_update.py's auto-merge decision (#224): a
# weekly update may merge itself only when nixpkgs alone moved, on the same
# branch. Run by the flake check `flake-update` as
# `python3 -I tests/flake-update.py <scripts directory>`.
import copy
import importlib.util
import pathlib
import sys
import unittest

spec = importlib.util.spec_from_file_location(
    "flake_update", pathlib.Path(sys.argv.pop(1)) / "flake_update.py"
)
flake_update = importlib.util.module_from_spec(spec)
spec.loader.exec_module(flake_update)


def node(owner, repo, rev, ref=None):
    original = {"type": "github", "owner": owner, "repo": repo}
    if ref:
        original["ref"] = ref
    return {
        "locked": {
            "type": "github",
            "owner": owner,
            "repo": repo,
            "rev": rev,
            "narHash": f"sha256-{rev}",
            "lastModified": 1,
        },
        "original": original,
    }


OLD = {
    "nodes": {
        "nixpkgs": node("NixOS", "nixpkgs", "a" * 40, "nixos-26.11"),
        "home-manager": node("nix-community", "home-manager", "b" * 40, "release-26.11"),
        "flake-compat": node("edolstra", "flake-compat", "c" * 40),
        "root": {"inputs": {"nixpkgs": "nixpkgs", "home-manager": "home-manager"}},
    },
    "root": "root",
    "version": 7,
}


def moved(lock, name, rev):
    new = copy.deepcopy(lock)
    new["nodes"][name]["locked"]["rev"] = rev
    new["nodes"][name]["locked"]["narHash"] = f"sha256-{rev}"
    return new


class NixpkgsOnly(unittest.TestCase):
    def test_only_nixpkgs_moved(self):
        self.assertTrue(flake_update.nixpkgs_only(OLD, moved(OLD, "nixpkgs", "d" * 40)))

    def test_another_input_moved_too(self):
        new = moved(moved(OLD, "nixpkgs", "d" * 40), "home-manager", "e" * 40)
        self.assertFalse(flake_update.nixpkgs_only(OLD, new))

    def test_an_input_of_an_input_moved(self):
        new = moved(moved(OLD, "nixpkgs", "d" * 40), "flake-compat", "e" * 40)
        self.assertFalse(flake_update.nixpkgs_only(OLD, new))

    def test_nothing_moved(self):
        self.assertFalse(flake_update.nixpkgs_only(OLD, copy.deepcopy(OLD)))

    def test_nixpkgs_changed_branch(self):
        new = moved(OLD, "nixpkgs", "d" * 40)
        new["nodes"]["nixpkgs"]["original"]["ref"] = "nixos-27.05"
        self.assertFalse(flake_update.nixpkgs_only(OLD, new))

    def test_other_input_moved_alone(self):
        self.assertFalse(flake_update.nixpkgs_only(OLD, moved(OLD, "home-manager", "e" * 40)))


if __name__ == "__main__":
    unittest.main(verbosity=2)
