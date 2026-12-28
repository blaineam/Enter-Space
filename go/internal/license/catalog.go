package license

// BuyURL is where "Unlock" buttons send people. The page lists the packs and
// hands off to the merchant of record's checkout.
const BuyURL = "https://wemiller.com/apps/enter-space/windows/"

// Info describes one pack for the UI.
type Info struct {
	Feature Feature `json:"feature"`
	Title   string  `json:"title"`
	Blurb   string  `json:"blurb"`
}

// Catalog is every pack, in display order.
var Catalog = []Info{
	{FeatureTheater, "Theater", "A movie and TV shelf over your own storage, with posters, details and continue watching."},
	{FeaturePhotos, "Photos", "A photo timeline over any storage: years, months, albums, and a slideshow."},
	{FeatureMusic, "Music", "A music library over your own storage: albums, artists, playlists."},
	{FeatureDoppel, "Doppel", "Find duplicate files, exact and look-alike, and clean them up safely."},
	{FeatureInspector, "Space Inspector", "See what is using space in any storage, folder by folder."},
}

// Distribution is "direct" (default: Windows installer, Linux packages, the
// sideloaded Android APK) or "play" (the `play` build tag, which
// android/scripts/build-android.sh sets). The Google Play build is the free
// tier only: it has no purchase, no licence entry and no word about either.
// Only tests assign it.
var Distribution = builtFor

// NoPurchases reports a build that must not sell or unlock anything.
func NoPurchases() bool { return Distribution == "play" }
