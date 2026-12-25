{ ... }:

{
  # sops-nix: secrets decrypted at activation time to /run/secrets/.
  # bedrock's own age identity (derived from its SSH host key) is a recipient on
  # secrets/bedrock.yaml; see .sops.yaml. Edit the secret values with
  # `sops secrets/bedrock.yaml`.
  sops.defaultSopsFile = ../../secrets/bedrock.yaml;
  sops.age.sshKeyPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];

  # Foyer (server dashboard, api-only)
  sops.secrets.foyer_jwt_secret = {
    owner = "foyer";
  };
}
