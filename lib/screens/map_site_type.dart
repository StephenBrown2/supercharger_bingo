import '../database/database.dart';

enum MapSiteType {
  all('All types'),
  v2('V2'),
  v3('V3'),
  v4('V4'),
  urban('Urban'),
  unknown('Unknown');

  const MapSiteType(this.label);
  final String label;

  bool matches(Site site) => switch (this) {
    all => true,
    v2 => site.stallsV2 > 0,
    v3 => site.stallsV3 > 0,
    v4 => site.stallsV4 > 0,
    urban => site.stallsUrban > 0,
    unknown =>
      site.stallsOther > 0 ||
          (site.stallsV2 <= 0 &&
              site.stallsV3 <= 0 &&
              site.stallsV4 <= 0 &&
              site.stallsUrban <= 0),
  };
}

/// The site's charger types, such as "V3" or "V2/V3". Null when unknown.
String? siteTypeLabel(Site site) {
  final label = [
    for (final type in [
      MapSiteType.v2,
      MapSiteType.v3,
      MapSiteType.v4,
      MapSiteType.urban,
    ])
      if (type.matches(site)) type.label,
  ].join('/');
  return label.isEmpty ? null : label;
}

/// [text] prefixed with the site's type and a dot, such as "V3 · Main St".
String withSiteType(Site site, String text) {
  final type = siteTypeLabel(site);
  return type == null ? text : '$type · $text';
}
