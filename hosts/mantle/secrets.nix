{ ... }:

{
  # Shared user secrets live in secrets/shared.yaml, decrypted at activation
  # with mantle's SSH host key (its age key is enrolled in ../../.sops.yaml).
  # Currently just the OpenRouter key, read by opencode at runtime via
  # {file:/run/secrets/openrouter_key} (see home/modules/opencode.nix).
  sops.defaultSopsFile = ../../secrets/shared.yaml;
  sops.age.sshKeyPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];

  sops.secrets.openrouter_key = {
    owner = "daniel";
    mode = "0400";
  };

  # Telegram api_id / api_hash for paloma, injected at RUNTIME into the app's
  # env by pkgs.paloma-wrapped (overlays/default.nix) — never baked into the
  # nix store. From the shared secret file (values added separately via
  # `sops secrets/shared.yaml`; keys: paloma_api_id, paloma_api_hash).
  sops.secrets.paloma_api_id = {
    owner = "daniel";
    mode = "0400";
  };
  sops.secrets.paloma_api_hash = {
    owner = "daniel";
    mode = "0400";
  };

  # construct's worker token for construct-worker.nix (`construct worker-token
  # mantle` on raven prints it; issuing a new one revokes the old). Its own
  # file, mantle + vista + daniel (.sops.yaml), not shared.yaml: it can read
  # the voice memos of the jobs mantle runs. Set it with
  # `sops secrets/mantle.yaml` (key construct_worker_token).
  sops.secrets.construct_worker_token = {
    sopsFile = ../../secrets/mantle.yaml;
    owner = "daniel";
    mode = "0400";
    restartUnits = [ "construct-worker.service" ];
  };

  # Foyer's JWT signing key. Its own file, mantle + daniel (.sops.yaml).
  sops.secrets.foyer_jwt_secret = {
    sopsFile = ../../secrets/mantle-foyer.yaml;
    owner = "foyer";
  };
}
