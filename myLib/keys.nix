# SSH public keys with user + root access across the fleet. Root's
# authorized_keys is derived from these (modules/bundles/nixos-users.nix), which
# is what lets `just deploy` activate over SSH on every host.
let
  # Hybrid ML-DSA-44 + Ed25519 (OpenSSH 10.6+). Private half in
  # op://Homelab/SSH Key - PQ, rendered onto every host by modules/networking/ssh.nix.
  # An older sshd skips the unknown type in authorized_keys, so listing it is harmless there.
  pq = "ssh-mldsa44-ed25519 AAAAE3NzaC1tbGRzYTQ0LWVkMjU1MTkAAAVAic2XVvj0ppfSBTiAEZuPmWRnIGqluc8ewA9EJSpozIES1rTYocKec07kh8lkbCGm/43M58+yE6Sx2OlYQa+on9TQ8TOdeuaeYI8iItegpAI6/2/ct5lcnS3CVWaDcMJH9x4U5iJ6b+AkgzdC4HwxGSAW9YFrATqO0Uz/pnh9bTn+5sZuZcsDWt3Q7sZl3OdVyHseFRsbNl7CpmqHZr7rpgyV9513xo73TZNJPwBuBZoLLeo1rKV58wmQjUV5pFiOA9a7NvCP+yuqdH9Fltvk0pImYVXUm85ESre4pvLyI6aDZ6t8ll25M9Sa+VRuIqq5r0mQtKRJBhDEXqWRpBBWl5SpcezrCPlU80LW4soGptgsgzHV1V6dThV5zA6jHrG9XV5QAV+ZxX/MZqtVCV+zWiTG2qbAIUibhOGuiWH9pGTr6iy9aYeHwuHpaHBKveXgyXKWfzy15T1dud+Nla7FJ/42ZxukVx0/YhMM2GkRUdW/P868lKkZHyXeoRsR66ugL4jkBFw2K5QRYU8H9oZVjsNyjwtNq0TuPO2VUoMsBahGrwNSdUDP9MQSvPZTmXSr3AcZKLU1aeNnRnkXTVEHcY5OS8Tej///vxMw5oOqYtUBK3DyeUBVOpDETK5YFpKQGgK5IpSSSIo5ABEYTnU8Ip//a/0nhWpJA+QIyKLv2yhfJ95gQAy64eQZpdV9h0qkgAhiM/mmdMyZCOJmI0wxExE17b1atODfhUdt1TMYbIGbnIJ2S+N9qq6aejnLpy3r94gwOnCJv7CMCVhqKhiahsJ5d5UXSLFEIj18YziI7NMOeYVwxUpSXrHth+gCWtNKFO/0VMmFR0jwPqL47fSLYfBirz3EmlXJzxR+bekal6MpHcX9S71ZtYJkVtx0HbbavUAAGNXH5rtImm8lz6SkTJ/m2FHAwfjWNJztJl1Ip0qUuy8xkIFEFvHC1kjmpxb3sYNcofBhzWF2ShhNRxNFhqNPKzlk5LaL5N2qGRtUVEh2K2TQpEqoU15P/CkMhv5HqbPjdd0MX7dPqonCR7O3t+TwqhTqJz/lSt3XkX/XOuERq0/G9TTm/Mw8SkBYax2SeN+QWKH6r3LPI1Jv3+327SJDeaS0Ben49AcKqXUKnvqD/PautZgu2pBJyJgOPlbM6P6KfufSCASzP8pjgl5zFjLejS8OJYFnR1B8SCbtyU4hOIP86nGzd2f+aG91JCdVZdAQYJplsQNm4DJ2rMqnRGGenDNUS6CG2uWWmWIMuaI3gBc/2ytfFs2jswvTSZF933erMdFSCcq1cU2IyMv02SILYnYCUwnWpdsfFA1BRetxk3BvPXJ6IcRMV1EJ0GhFUI84ALFW2/ZhlxSocyfaxzafV26cVxra//QUtdLWmcUAHUK9g1Qyf0yiSD/7cIl+pRoQ6pvDqJCJ0hFCLcZWscyJtnUeMDr/gvTe2JsEIBIlZ9SeEw0cSaXBkzCI8rGhBpEHzfMc7rRa2gIeDl2tJPP8qwGnIA2B7ENT0DynqH4NpVjMVpGB3RmIZmyfwQh6PcR98E2rEn5+6vz2tEs81qo5ew2kari3G5ujqx4370T/e8HSit4gUmQbNUT9e0ZFznsAt254sb/UleSRv0p26X4PhD81paa1kpzaefENrgseyDjL65IaL5mM4tCvoH8+keeF1SZ1KasD91yEzGoZM9UnQKpsHdHt/uh2yCWgPjwQq5Nau+UoSSQeVybthRxJXKEwKD5sHG+fXKPewpN4hSF8HQ7/lOWxV/KTr7l/VIXXH0kV7iojtLyDFXvZs+nV alex.cramt@gmail.com (pq)";
  # github.com only, not authorized anywhere: GitHub takes no post-quantum keys
  # yet (its server-sig-algs had no ML-DSA on 2026-12-21). Swap it for `pq` once
  # it does. Private half in op://Homelab/SSH Key - GitHub.
  github = "ecdsa-sha2-nistp384 AAAAE2VjZHNhLXNoYTItbmlzdHAzODQAAAAIbmlzdHAzODQAAABhBFuL6cg1bzf8Ttz1NBc8pKTkPIaTom3CLAbAWtZlA0/Sh8c4T+VM2n2h+Tft4QuTDbOJrgujDTH+mFA4ad/hQOCYMZeH5A97RCJu8gNnt6Ju3l2eXaAKmWKsO6UQbpLnMQ== alex.cramt@gmail.com (github)";
in {
  inherit pq github;
  alex = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIwaPHqAJyayzLGfkEhwoDskUUyTr0aEovcc1Nzg2zXH alex.cramt@gmail.com"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIWPMez5MadLlJ+NbdUJBDpd3MWCYI28gvA4Ddi5wD8I alex.cramt@gmail.com"
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMHteAL112dycYVBLCRppKjK7+cgRIXrXMwV3jHHojrH solemn-simulacrum@luna (auth)"
    pq
  ];
}
