let
  user = {
    name = "daniel";
    fullname = "Daniel Miller";
    email = "daniel@matv.io";
    # Public half of ~/.ssh/mainkey: logs in to every host and signs commits.
    sshKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINdRcH2UWe31VdU62j3Ksbb6LDyS1APNW1BQMM8mvsej";
    sshLogin = "${user.sshKey} ${user.email}";
  };
in
{
  inherit user;
}
