# The end of life of a NixOS release, as a Unix time (#224): the start (UTC,
# Coordinated Universal Time) of the day after its last supported day. A
# YY.05 release is supported to 31 December of its year, and a YY.11 release
# to 30 June of the next (seven months after release, by NixOS's policy).
# The alert NixosReleaseEnding (rules.nix) counts down to it.
#
# A plain function of the release string, `config.system.nixos.release`
# (for example "26.11"). The date to seconds uses the days-from-civil
# algorithm (Howard Hinnant's), since Nix has no date functions.
release:
let
  parts = builtins.match "([0-9]{2})\\.(05|11)" release;
  year = 2000 + builtins.fromJSON (builtins.head parts);
  month = builtins.elemAt parts 1;
  # The day after the last supported day: 1 January or 1 July of the next
  # year.
  y = year + 1;
  m = if month == "05" then 1 else 7;

  # Days since 1970-01-01 of y-m-01, for a proleptic Gregorian calendar.
  daysFromCivil =
    yy: mm: dd:
    let
      y' = if mm <= 2 then yy - 1 else yy;
      era = builtins.div y' 400;
      yoe = y' - era * 400;
      mp = if mm > 2 then mm - 3 else mm + 9;
      doy = builtins.div (153 * mp + 2) 5 + dd - 1;
      doe = yoe * 365 + builtins.div yoe 4 - builtins.div yoe 100 + doy;
    in
    era * 146097 + doe - 719468;
in
if parts == null then
  throw "release-end.nix: not a NixOS release (YY.05 or YY.11): ${release}"
else
  daysFromCivil y m 1 * 86400
