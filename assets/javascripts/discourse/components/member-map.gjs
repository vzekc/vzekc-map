import Component from "@glimmer/component";
import { tracked } from "@glimmer/tracking";
import { action } from "@ember/object";
import { concat, fn } from "@ember/helper";
import { on } from "@ember/modifier";
import didInsert from "@ember/render-modifiers/modifiers/did-insert";
import didUpdate from "@ember/render-modifiers/modifiers/did-update";
import willDestroy from "@ember/render-modifiers/modifiers/will-destroy";
import { service } from "@ember/service";
import DButton from "discourse/components/d-button";
import { ajax } from "discourse/lib/ajax";
import { popupAjaxError } from "discourse/lib/ajax-error";
import icon from "discourse/helpers/d-icon";
import getURL from "discourse/lib/get-url";
import { eq, not, and } from "truth-helpers";
import { i18n } from "discourse-i18n";
import Composer from "discourse/models/composer";

// Leaflet CDN URLs
const LEAFLET_CSS_URL = "https://unpkg.com/leaflet@1.9.4/dist/leaflet.css";
const LEAFLET_JS_URL = "https://unpkg.com/leaflet@1.9.4/dist/leaflet.js";
const MARKER_CLUSTER_CSS_URL =
  "https://unpkg.com/leaflet.markercluster@1.5.3/dist/MarkerCluster.css";
const MARKER_CLUSTER_DEFAULT_CSS_URL =
  "https://unpkg.com/leaflet.markercluster@1.5.3/dist/MarkerCluster.Default.css";
const MARKER_CLUSTER_JS_URL =
  "https://unpkg.com/leaflet.markercluster@1.5.3/dist/leaflet.markercluster.js";

// Storage key for map state
const MAP_STATE_KEY = "vzekc-map-state";

// Marker colors
const MARKER_COLORS = {
  member: "#2a9d8f", // teal for members
  poi: "#8338ec",    // purple for POIs
  target: "#e76f51", // orange for a place shown via the target parameter
  home: "#264653", // dark blue for the own location next to a target
};

export default class MemberMap extends Component {
  @service siteSettings;
  @service currentUser;
  @service dialog;
  @service composer;

  @tracked loading = true;
  @tracked error = null;
  @tracked hasHomeLocation = false;
  @tracked locations = [];
  @tracked isAddingLocation = false;
  @tracked isSavingLocation = false;
  @tracked showLocationPicker = false;
  @tracked searchQuery = "";
  @tracked searchResults = [];
  @tracked isSearching = false;
  @tracked showSearchResults = false;
  @tracked showLayerMenu = false;
  @tracked layerMembers = true;
  @tracked layerPois = true;
  @tracked pois = [];
  @tracked showAddMenu = false;
  @tracked addingPoi = false;
  @tracked showHelpOverlay = false;
  @tracked targetInfo = null;

  map = null;
  markerCluster = null;
  poiCluster = null;
  searchMarker = null;
  targetLayer = null;
  targetLatLng = null;
  // Set while a target is shown: the map then shows only the target, the
  // members named by the members parameter and the current user
  focused = false;
  mapClickHandler = null;
  escapeHandler = null;
  locationPickerClickOutsideHandler = null;
  searchDebounceTimer = null;
  searchClickOutsideHandler = null;
  layerMenuClickOutsideHandler = null;
  addMenuClickOutsideHandler = null;
  urlUpdateTimer = null;
  popstateHandler = null;
  isRestoringFromUrl = false;
  initialUrlSet = false;

  get defaultCenter() {
    return [
      this.siteSettings.vzekc_map_default_center_lat || 51.1657,
      this.siteSettings.vzekc_map_default_center_lng || 10.4515,
    ];
  }

  get defaultZoom() {
    return this.siteSettings.vzekc_map_default_zoom || 6;
  }

  get currentUserLocation() {
    if (!this.currentUser) {
      return null;
    }
    const userLoc = this.locations.find(
      (loc) => loc.user.id === this.currentUser.id
    );
    return userLoc?.coordinates?.[0] || null;
  }

  get currentUserLocations() {
    if (!this.currentUser) {
      return [];
    }
    const userLoc = this.locations.find(
      (loc) => loc.user.id === this.currentUser.id
    );
    return userLoc?.coordinates || [];
  }

  get poiEnabled() {
    return this.siteSettings.vzekc_map_poi_enabled && this.siteSettings.vzekc_map_poi_category_id;
  }

  @action
  async setupMap(element) {
    try {
      this.locations = this.args.locations || [];
      this.hasHomeLocation = !!this.currentUserLocation;

      // Restore layer visibility from session storage
      this.restoreLayerState();

      await this.loadLeaflet();
      this.initializeMap(element);
      this.focused = !!this.args.target;
      if (!this.args.target) {
        this.restoreMapPosition();
      }
      this.addMarkers();
      if (this.args.target) {
        await this.showTarget();
      }
      await this.loadPois();
      this.setupMapStateTracking();

      this.loading = false;
    } catch (e) {
      // eslint-disable-next-line no-console
      console.error("Failed to initialize map:", e);
      this.error = e.message;
      this.loading = false;
    }
  }

  restoreMapPosition() {
    // Priority 1: POI parameter passed from controller
    if (this.applyPoiParam()) {
      return;
    }

    // Priority 2: URL hash
    const hashState = this.parseUrlHash();
    if (hashState) {
      this.isRestoringFromUrl = true;
      this.map.setView([hashState.lat, hashState.lng], hashState.zoom);
      this.isRestoringFromUrl = false;
      this.initialUrlSet = true;
      return;
    }

    // Priority 3: Default view (no URL update until user moves map)
  }

  applyPoiParam() {
    const poiParam = this.args.poi;

    if (poiParam) {
      const parts = poiParam.split(",");
      if (parts.length >= 2) {
        const lat = parseFloat(parts[0]);
        const lng = parseFloat(parts[1]);
        const zoom = parts.length >= 3 ? parseInt(parts[2], 10) : 15;

        if (!isNaN(lat) && !isNaN(lng)) {
          this.isRestoringFromUrl = true;
          this.map.setView([lat, lng], zoom);
          this.isRestoringFromUrl = false;

          // Update URL hash to reflect POI position
          this.updateUrlHash(lat, lng, zoom, true);
          this.initialUrlSet = true;
          return true;
        }
      }
    }
    return false;
  }

  @action
  onPoiParamChanged() {
    if (this.map && this.args.poi) {
      this.applyPoiParam();
    }
  }

  /**
   * Usernames from the members parameter: members shown with the target
   *
   * @returns {Array<string>|null}
   */
  get memberUsernames() {
    const names = (this.args.members || "")
      .split(",")
      .map((name) => name.trim())
      .filter(Boolean);
    return names.length ? names : null;
  }

  /**
   * Shows the place named by the target parameter (e.g. "69502 Hemsbach")
   * with a marker. Lines labelled with the straight-line distance connect it
   * to the nearest home location of each member named by the members
   * parameter and of the current user.
   */
  async showTarget() {
    const L = window.L;
    const query = this.args.target;
    const label = this.args.targetLabel || query;

    const place = this.parseTargetAt() || (await this.geocodePlace(query));
    if (!place || place.failed) {
      this.targetInfo = {
        label,
        notFound: !place,
        lookupFailed: !!place?.failed,
      };
      this.unfocus();
      return;
    }

    this.targetLatLng = L.latLng(place.lat, place.lng);
    this.drawTarget();
  }

  /**
   * Draws the target, the relevant members' and the current user's markers
   * with their distance lines, and fits the map to them. Runs again when the
   * current user adds or deletes a location.
   */
  drawTarget() {
    const L = window.L;
    const query = this.args.target;
    const label = this.args.targetLabel || query;
    const targetLatLng = this.targetLatLng;

    if (this.targetLayer) {
      this.map.removeLayer(this.targetLayer);
    }
    this.targetLayer = L.layerGroup().addTo(this.map);
    this.addLabelMarker(targetLatLng, query, MARKER_COLORS.target);

    const memberEnds = (this.memberUsernames || []).map((username) => ({
      username,
      markerLabel: `@${username}`,
      color: MARKER_COLORS.member,
      location: this.nearestLocation(
        this.locations.find(
          (loc) => loc.user.username.toLowerCase() === username.toLowerCase()
        )?.coordinates,
        targetLatLng
      ),
    }));
    const ownIsMember = memberEnds.some(
      (end) =>
        end.username.toLowerCase() === this.currentUser?.username?.toLowerCase()
    );
    const ownEnd =
      this.currentUser && !ownIsMember
        ? {
            markerLabel: i18n("vzekc_map.target.your_location"),
            color: MARKER_COLORS.home,
            location: this.nearestLocation(
              this.currentUserLocations,
              targetLatLng
            ),
          }
        : null;
    const ends = ownEnd ? [...memberEnds, ownEnd] : memberEnds;

    const bounds = [targetLatLng];
    ends.forEach((end) => {
      if (!end.location) {
        return;
      }
      const endLatLng = L.latLng(end.location.lat, end.location.lng);
      end.distance = this.formatDistance(endLatLng.distanceTo(targetLatLng));
      bounds.push(endLatLng);
      this.addLabelMarker(endLatLng, end.markerLabel, end.color);
      L.polyline([endLatLng, targetLatLng], {
        color: MARKER_COLORS.target,
        weight: 3,
        dashArray: "8 8",
        interactive: false,
      })
        .bindTooltip(end.distance, {
          permanent: true,
          direction: "center",
          className: "member-map-distance-tooltip",
        })
        .addTo(this.targetLayer);
    });

    this.targetInfo = {
      label,
      members: memberEnds.length
        ? memberEnds.map(({ username, distance }) => ({ username, distance }))
        : null,
      ownDistance: ownEnd?.distance,
      ownHomeName:
        ownEnd?.location && this.getLocationDisplayName(ownEnd.location),
      ownMissing: !!ownEnd && !ownEnd.location,
    };

    if (bounds.length > 1) {
      // The extra top padding keeps markers clear of the toolbar
      this.map.fitBounds(L.latLngBounds(bounds), {
        paddingTopLeft: [80, 130],
        paddingBottomRight: [80, 60],
        maxZoom: 13,
      });
    } else {
      this.map.setView(targetLatLng, 11);
    }
  }

  addLabelMarker(latLng, text, color) {
    const L = window.L;
    const markerIcon = L.divIcon({
      className: "member-map-marker member-map-target-marker",
      html: `
        <div class="member-map-marker-label" style="background-color: ${color}">
          ${this.escapeHtml(text)}
          <span class="member-map-marker-arrow" style="border-top-color: ${color}"></span>
        </div>
      `,
      iconSize: null,
      iconAnchor: [0, 0],
    });
    L.marker(latLng, { icon: markerIcon, zIndexOffset: 1000 }).addTo(
      this.targetLayer
    );
  }

  nearestLocation(locations, targetLatLng) {
    const L = window.L;
    let nearest = null;
    let nearestDistance = Infinity;
    (locations || []).forEach((location) => {
      const distance = targetLatLng.distanceTo(
        L.latLng(location.lat, location.lng)
      );
      if (distance < nearestDistance) {
        nearestDistance = distance;
        nearest = location;
      }
    });
    return nearest;
  }

  formatDistance(meters) {
    const km = meters / 1000;
    return i18n("vzekc_map.target.distance_km", {
      distance: km.toLocaleString(undefined, {
        maximumFractionDigits: km < 10 ? 1 : 0,
      }),
    });
  }

  /**
   * Position from the target_at parameter ("lat,lng"), given when the linking
   * page already knows where the target is
   *
   * @returns {{lat: number, lng: number}|null}
   */
  parseTargetAt() {
    const [lat, lng] = (this.args.targetAt || "").split(",").map(parseFloat);
    return Number.isFinite(lat) && Number.isFinite(lng) ? { lat, lng } : null;
  }

  /**
   * Looks up a place with Nominatim
   *
   * @returns {Promise<{lat: number, lng: number}|{failed: true}|null>} null
   *   when the place is unknown, { failed: true } when Nominatim cannot be reached
   */
  async geocodePlace(query) {
    const url = new URL("https://nominatim.openstreetmap.org/search");
    url.searchParams.set("q", query);
    url.searchParams.set("format", "json");
    url.searchParams.set("limit", "1");
    // Bias towards Germany/Europe
    url.searchParams.set("viewbox", "-10,35,30,60");
    url.searchParams.set("bounded", "0");

    try {
      const response = await fetch(url, {
        headers: { "Accept-Language": "de,en" },
      });
      if (!response.ok) {
        return { failed: true };
      }
      const [item] = await response.json();
      return item
        ? { lat: parseFloat(item.lat), lng: parseFloat(item.lon) }
        : null;
    } catch {
      return { failed: true };
    }
  }

  /**
   * Shows all members and POIs again
   */
  unfocus() {
    if (!this.focused) {
      return;
    }
    this.focused = false;
    this.rebuildMarkers();
    this.loadPois();
  }

  @action
  dismissTargetInfo() {
    this.targetInfo = null;
    if (this.targetLayer && this.map) {
      this.map.removeLayer(this.targetLayer);
    }
    this.targetLayer = null;
    this.targetLatLng = null;
    this.unfocus();
  }

  @action
  destroyMap() {
    this.saveLayerState();
    this.exitAddingMode();
    this.cleanupLocationPickerClickOutside();
    this.cleanupSearchClickOutside();
    this.cleanupLayerMenuClickOutside();
    this.cleanupAddMenuClickOutside();
    if (this.searchDebounceTimer) {
      clearTimeout(this.searchDebounceTimer);
      this.searchDebounceTimer = null;
    }
    if (this.urlUpdateTimer) {
      clearTimeout(this.urlUpdateTimer);
      this.urlUpdateTimer = null;
    }
    if (this.popstateHandler) {
      window.removeEventListener("popstate", this.popstateHandler);
      this.popstateHandler = null;
    }
    if (this.deleteClickHandler && this.map) {
      this.map.getContainer().removeEventListener("click", this.deleteClickHandler, true);
      this.deleteClickHandler = null;
    }
    if (this.map) {
      this.map.remove();
      this.map = null;
    }
  }

  saveLayerState() {
    const state = {
      layerMembers: this.layerMembers,
      layerPois: this.layerPois,
    };
    sessionStorage.setItem(MAP_STATE_KEY, JSON.stringify(state));
  }

  restoreLayerState() {
    const savedState = sessionStorage.getItem(MAP_STATE_KEY);
    if (savedState) {
      try {
        const state = JSON.parse(savedState);
        if (typeof state.layerMembers === "boolean") {
          this.layerMembers = state.layerMembers;
        }
        if (typeof state.layerPois === "boolean") {
          this.layerPois = state.layerPois;
        }
      } catch (e) {
        // Ignore invalid state
      }
    }
  }

  parseUrlHash() {
    const hash = window.location.hash;
    // Format: #map=zoom/lat/lng
    const match = hash.match(/^#map=(\d+)\/(-?\d+\.?\d*)\/(-?\d+\.?\d*)$/);
    if (match) {
      return {
        zoom: parseInt(match[1], 10),
        lat: parseFloat(match[2]),
        lng: parseFloat(match[3]),
      };
    }
    return null;
  }

  updateUrlHash(lat, lng, zoom, replace = false) {
    const hash = `#map=${zoom}/${lat.toFixed(5)}/${lng.toFixed(5)}`;
    if (replace) {
      window.history.replaceState(null, "", hash);
    } else {
      window.history.pushState(null, "", hash);
    }
  }

  setupMapStateTracking() {
    // Save state when map moves or zooms
    this.map.on("moveend", () => this.onMapMoved());
    this.map.on("zoomend", () => this.onMapMoved());

    // Handle browser back/forward navigation
    this.popstateHandler = () => {
      const hashState = this.parseUrlHash();
      if (hashState && this.map) {
        this.isRestoringFromUrl = true;
        this.map.setView([hashState.lat, hashState.lng], hashState.zoom);
        this.isRestoringFromUrl = false;
      }
    };
    window.addEventListener("popstate", this.popstateHandler);
  }

  onMapMoved() {
    // Don't update URL if we're restoring from URL (back/forward navigation)
    if (this.isRestoringFromUrl) {
      return;
    }

    // Debounce URL updates to avoid too many history entries
    if (this.urlUpdateTimer) {
      clearTimeout(this.urlUpdateTimer);
    }
    this.urlUpdateTimer = setTimeout(() => {
      const center = this.map.getCenter();
      const zoom = this.map.getZoom();
      // Use replaceState for initial URL to avoid extra history entry
      const useReplace = !this.initialUrlSet;
      this.updateUrlHash(center.lat, center.lng, zoom, useReplace);
      this.initialUrlSet = true;
      this.urlUpdateTimer = null;
    }, 500);
  }

  @action
  goToHome() {
    const userLocations = this.currentUserLocations;
    if (!userLocations.length || !this.map) {
      return;
    }

    // If only one location, go directly with smart zoom
    if (userLocations.length === 1) {
      this.goToLocationWithSmartZoom(userLocations[0]);
      return;
    }

    // Multiple locations - show picker
    this.showLocationPicker = true;
    this.setupLocationPickerClickOutside();
  }

  @action
  selectLocation(location) {
    this.hideLocationPicker();
    this.goToLocationWithSmartZoom(location);
  }

  @action
  hideLocationPicker() {
    this.showLocationPicker = false;
    this.cleanupLocationPickerClickOutside();
  }

  setupLocationPickerClickOutside() {
    // Close picker when clicking outside
    this.locationPickerClickOutsideHandler = (e) => {
      if (!e.target.closest(".member-map-location-picker") &&
          !e.target.closest(".member-map-home-btn")) {
        this.hideLocationPicker();
      }
    };
    // Use setTimeout to avoid immediate trigger from the button click
    setTimeout(() => {
      document.addEventListener("click", this.locationPickerClickOutsideHandler);
    }, 0);
  }

  cleanupLocationPickerClickOutside() {
    if (this.locationPickerClickOutsideHandler) {
      document.removeEventListener("click", this.locationPickerClickOutsideHandler);
      this.locationPickerClickOutsideHandler = null;
    }
  }

  goToLocationWithSmartZoom(targetLocation) {
    if (!this.map || !targetLocation) {
      return;
    }

    const L = window.L;
    const targetLatLng = L.latLng(targetLocation.lat, targetLocation.lng);

    // Find nearest other member (excluding current user's locations)
    const nearestNeighbor = this.findNearestNeighbor(targetLatLng);

    if (nearestNeighbor) {
      // Fit bounds to show both target and nearest neighbor
      const bounds = L.latLngBounds([targetLatLng, nearestNeighbor]);
      this.map.fitBounds(bounds, {
        padding: [50, 50],
        maxZoom: 15,
      });
    } else {
      // No other members, just center on target with saved zoom or default
      this.map.setView(targetLatLng, targetLocation.zoom || 12);
    }
  }

  findNearestNeighbor(targetLatLng) {
    const L = window.L;
    let nearestLatLng = null;
    let nearestDistance = Infinity;

    this.locations.forEach((location) => {
      // Skip current user's locations
      if (location.user.id === this.currentUser?.id) {
        return;
      }

      location.coordinates?.forEach((coord) => {
        const coordLatLng = L.latLng(coord.lat, coord.lng);
        const distance = targetLatLng.distanceTo(coordLatLng);

        if (distance < nearestDistance) {
          nearestDistance = distance;
          nearestLatLng = coordLatLng;
        }
      });
    });

    return nearestLatLng;
  }

  getLocationDisplayName(location) {
    if (location.name) {
      return location.name;
    }
    // Fallback to coordinates if no name
    return `${location.lat.toFixed(4)}, ${location.lng.toFixed(4)}`;
  }

  @action
  onSearchInput(event) {
    const query = event.target.value;
    this.searchQuery = query;

    // Remove search marker when user starts typing
    this.removeSearchMarker();

    // Clear previous timer
    if (this.searchDebounceTimer) {
      clearTimeout(this.searchDebounceTimer);
    }

    // Require at least 2 chars, or 3 if starting with @ (since @ is stripped)
    const minLength = query.startsWith("@") ? 3 : 2;
    if (query.length < minLength) {
      this.searchResults = [];
      this.showSearchResults = false;
      return;
    }

    // Debounce search
    this.searchDebounceTimer = setTimeout(() => {
      this.performSearch(query);
    }, 300);
  }

  @action
  onSearchFocus() {
    if (this.searchQuery.length >= 2 && this.searchResults.length > 0) {
      this.showSearchResults = true;
      this.setupSearchClickOutside();
    }
  }

  @action
  onSearchKeydown(event) {
    if (event.key === "Escape") {
      this.hideSearchResults();
      event.target.blur();
    }
  }

  async performSearch(query) {
    this.isSearching = true;
    this.showSearchResults = true;
    this.setupSearchClickOutside();

    const results = [];

    // Check if query starts with @ for member-only search
    const membersOnly = query.startsWith("@");
    const searchTerm = membersOnly ? query.slice(1) : query;
    const searchTermLower = searchTerm.toLowerCase();

    // Search members by username - include all locations for each matching user
    this.locations.forEach((location) => {
      if (location.user.username.toLowerCase().includes(searchTermLower)) {
        location.coordinates?.forEach((coord) => {
          results.push({
            type: "member",
            label: `@${location.user.username}`,
            sublabel: coord.name || `${coord.lat.toFixed(4)}, ${coord.lng.toFixed(4)}`,
            lat: coord.lat,
            lng: coord.lng,
            zoom: coord.zoom,
          });
        });
      }
    });

    // Only search POIs and places if not in member-only mode
    if (!membersOnly) {
      // Search POIs by title
      if (this.poiEnabled) {
        this.pois.forEach((poi) => {
          if (poi.title.toLowerCase().includes(searchTermLower)) {
            results.push({
              type: "poi",
              label: poi.title,
              sublabel: poi.coordinates.name || `${poi.coordinates.lat.toFixed(4)}, ${poi.coordinates.lng.toFixed(4)}`,
              lat: poi.coordinates.lat,
              lng: poi.coordinates.lng,
              zoom: poi.coordinates.zoom || 15,
              topicUrl: `/t/${poi.slug}/${poi.topic_id}`,
            });
          }
        });
      }

      // Search places via Nominatim
      try {
        const placeResults = await this.searchPlaces(query);
        results.push(...placeResults);
      } catch (e) {
        // eslint-disable-next-line no-console
        console.error("Place search failed:", e);
      }
    }

    this.searchResults = results;
    this.isSearching = false;
  }

  async searchPlaces(query) {
    const url = new URL("https://nominatim.openstreetmap.org/search");
    url.searchParams.set("q", query);
    url.searchParams.set("format", "json");
    url.searchParams.set("limit", "5");
    url.searchParams.set("addressdetails", "1");
    // Bias towards Germany/Europe
    url.searchParams.set("viewbox", "-10,35,30,60");
    url.searchParams.set("bounded", "0");

    const response = await fetch(url, {
      headers: {
        "Accept-Language": "de,en",
      },
    });

    if (!response.ok) {
      return [];
    }

    const data = await response.json();
    return data.map((item) => ({
      type: "place",
      label: item.display_name.split(",").slice(0, 2).join(","),
      sublabel: item.display_name.split(",").slice(2, 4).join(",").trim(),
      lat: parseFloat(item.lat),
      lng: parseFloat(item.lon),
      zoom: this.getZoomForPlaceType(item.type, item.class),
    }));
  }

  getZoomForPlaceType(type, placeClass) {
    // Return appropriate zoom level based on place type
    if (type === "house" || type === "building") return 18;
    if (type === "street" || type === "road") return 16;
    if (type === "suburb" || type === "neighbourhood") return 14;
    if (type === "city" || type === "town") return 12;
    if (type === "county" || type === "state") return 9;
    if (placeClass === "boundary") return 10;
    return 13;
  }

  @action
  selectSearchResult(result) {
    this.hideSearchResults();
    this.searchQuery = result.label;

    if (this.map) {
      const L = window.L;
      const targetLatLng = L.latLng(result.lat, result.lng);

      // Remove any existing search marker
      this.removeSearchMarker();

      // Determine zoom level - ensure minimum of 15 for adding locations
      const minZoomForAdding = 15;
      let targetZoom = result.zoom || 15;

      if (result.type === "member") {
        // Enable member layer if disabled
        if (!this.layerMembers) {
          this.layerMembers = true;
          this.updateLayerVisibility();
          this.saveLayerState();
        }
        // For members, use smart zoom but ensure minimum zoom
        const nearestNeighbor = this.findNearestNeighborExcluding(targetLatLng, result.label.slice(1));
        if (nearestNeighbor) {
          const bounds = L.latLngBounds([targetLatLng, nearestNeighbor]);
          this.map.fitBounds(bounds, { padding: [50, 50], maxZoom: minZoomForAdding });
          // After fitBounds, check if zoom is too low
          if (this.map.getZoom() < minZoomForAdding) {
            this.map.setView(targetLatLng, minZoomForAdding);
          }
        } else {
          this.map.setView(targetLatLng, Math.max(targetZoom, minZoomForAdding));
        }
      } else if (result.type === "poi") {
        // Enable POI layer if disabled
        if (!this.layerPois) {
          this.layerPois = true;
          this.updateLayerVisibility();
          this.saveLayerState();
        }
        // For POIs, zoom in appropriately
        this.map.setView(targetLatLng, Math.max(targetZoom, minZoomForAdding));
      } else {
        // For places, zoom to the location and add search marker
        this.map.setView(targetLatLng, Math.max(targetZoom, minZoomForAdding));
        this.addSearchMarker(targetLatLng);
      }
    }
  }

  addSearchMarker(latLng) {
    const L = window.L;

    // Create a small red pin marker
    const markerIcon = L.divIcon({
      className: "search-result-marker",
      html: `<div class="search-result-marker-pin"></div>`,
      iconSize: [16, 24],
      iconAnchor: [8, 24],
    });

    this.searchMarker = L.marker(latLng, { icon: markerIcon });
    this.searchMarker.addTo(this.map);
  }

  removeSearchMarker() {
    if (this.searchMarker) {
      this.map.removeLayer(this.searchMarker);
      this.searchMarker = null;
    }
  }

  findNearestNeighborExcluding(targetLatLng, excludeUsername) {
    const L = window.L;
    let nearestLatLng = null;
    let nearestDistance = Infinity;

    this.locations.forEach((location) => {
      if (location.user.username === excludeUsername) {
        return;
      }

      location.coordinates?.forEach((coord) => {
        const coordLatLng = L.latLng(coord.lat, coord.lng);
        const distance = targetLatLng.distanceTo(coordLatLng);

        if (distance < nearestDistance) {
          nearestDistance = distance;
          nearestLatLng = coordLatLng;
        }
      });
    });

    return nearestLatLng;
  }

  hideSearchResults() {
    this.showSearchResults = false;
    this.cleanupSearchClickOutside();
  }

  setupSearchClickOutside() {
    if (this.searchClickOutsideHandler) return;

    this.searchClickOutsideHandler = (e) => {
      if (!e.target.closest(".member-map-search")) {
        this.hideSearchResults();
      }
    };
    setTimeout(() => {
      document.addEventListener("click", this.searchClickOutsideHandler);
    }, 0);
  }

  cleanupSearchClickOutside() {
    if (this.searchClickOutsideHandler) {
      document.removeEventListener("click", this.searchClickOutsideHandler);
      this.searchClickOutsideHandler = null;
    }
  }

  // Layer control methods
  @action
  toggleLayerMenu() {
    this.showLayerMenu = !this.showLayerMenu;
    if (this.showLayerMenu) {
      this.setupLayerMenuClickOutside();
    } else {
      this.cleanupLayerMenuClickOutside();
    }
  }

  @action
  hideLayerMenu() {
    this.showLayerMenu = false;
    this.cleanupLayerMenuClickOutside();
  }

  setupLayerMenuClickOutside() {
    this.layerMenuClickOutsideHandler = (e) => {
      if (!e.target.closest(".member-map-layer-container")) {
        this.hideLayerMenu();
      }
    };
    setTimeout(() => {
      document.addEventListener("click", this.layerMenuClickOutsideHandler);
    }, 0);
  }

  cleanupLayerMenuClickOutside() {
    if (this.layerMenuClickOutsideHandler) {
      document.removeEventListener("click", this.layerMenuClickOutsideHandler);
      this.layerMenuClickOutsideHandler = null;
    }
  }

  @action
  toggleMemberLayer(event) {
    this.layerMembers = event.target.checked;
    this.updateLayerVisibility();
    this.saveLayerState();
  }

  @action
  togglePoiLayer(event) {
    this.layerPois = event.target.checked;
    this.updateLayerVisibility();
    this.saveLayerState();
  }

  updateLayerVisibility() {
    if (!this.map) return;

    if (this.markerCluster) {
      if (this.layerMembers) {
        this.map.addLayer(this.markerCluster);
      } else {
        this.map.removeLayer(this.markerCluster);
      }
    }

    if (this.poiCluster) {
      if (this.layerPois) {
        this.map.addLayer(this.poiCluster);
      } else {
        this.map.removeLayer(this.poiCluster);
      }
    }
  }

  // POI loading and display
  async loadPois() {
    if (!this.poiEnabled || this.focused) return;

    try {
      const result = await ajax("/vzekc-map/pois.json");
      this.pois = result.pois || [];
      this.addPoiMarkers();
    } catch (e) {
      // eslint-disable-next-line no-console
      console.error("Failed to load POIs:", e);
    }
  }

  addPoiMarkers() {
    if (!this.poiCluster) return;

    this.poiCluster.clearLayers();
    if (!this.pois.length) return;

    const L = window.L;
    const poiColor = MARKER_COLORS.poi;

    this.pois.forEach((poi) => {
      const markerIcon = L.divIcon({
        className: "poi-map-marker",
        html: `
          <div class="poi-map-marker-label" style="background-color: ${poiColor}">
            ${this.escapeHtml(poi.title)}
            <span class="poi-map-marker-arrow" style="border-top-color: ${poiColor}"></span>
          </div>
        `,
        iconSize: null,
        iconAnchor: [0, 0],
      });

      const marker = L.marker([poi.coordinates.lat, poi.coordinates.lng], { icon: markerIcon });
      const topicUrl = getURL(`/t/${poi.slug}/${poi.topic_id}`);

      // Navigate to POI topic on click
      marker.on("click", () => {
        if (!this.isAddingLocation) {
          window.location.href = topicUrl;
        }
      });

      this.poiCluster.addLayer(marker);
    });

    if (this.layerPois) {
      this.map.addLayer(this.poiCluster);
    }
  }

  // Add menu methods
  @action
  toggleAddMenu() {
    if (this.isAddingLocation) {
      this.exitAddingMode();
      return;
    }

    // If POI is not enabled, directly start adding home location
    if (!this.poiEnabled) {
      this.startAddHomeLocation();
      return;
    }

    this.showAddMenu = !this.showAddMenu;
    if (this.showAddMenu) {
      this.setupAddMenuClickOutside();
    } else {
      this.cleanupAddMenuClickOutside();
    }
  }

  @action
  hideAddMenu() {
    this.showAddMenu = false;
    this.cleanupAddMenuClickOutside();
  }

  setupAddMenuClickOutside() {
    this.addMenuClickOutsideHandler = (e) => {
      if (!e.target.closest(".member-map-add-container")) {
        this.hideAddMenu();
      }
    };
    setTimeout(() => {
      document.addEventListener("click", this.addMenuClickOutsideHandler);
    }, 0);
  }

  cleanupAddMenuClickOutside() {
    if (this.addMenuClickOutsideHandler) {
      document.removeEventListener("click", this.addMenuClickOutsideHandler);
      this.addMenuClickOutsideHandler = null;
    }
  }

  @action
  startAddHomeLocation() {
    this.hideAddMenu();
    this.addingPoi = false;
    this.enterAddingMode();
  }

  @action
  startAddPoi() {
    this.hideAddMenu();
    this.addingPoi = true;
    this.enterAddingMode();
  }

  @action
  resetView() {
    if (this.map) {
      this.map.setView(this.defaultCenter, this.defaultZoom);
    }
  }

  @action
  toggleHelpOverlay() {
    this.showHelpOverlay = !this.showHelpOverlay;
  }

  @action
  closeHelpOverlay() {
    this.showHelpOverlay = false;
  }

  @action
  stopPropagation(event) {
    event.stopPropagation();
  }

  enterAddingMode() {
    if (!this.map) {
      return;
    }

    this.isAddingLocation = true;

    // Change cursor to crosshair
    this.map.getContainer().style.cursor = "crosshair";

    // Listen for map clicks
    this.mapClickHandler = async (e) => {
      if (this.addingPoi) {
        await this.addPoi(e.latlng.lat, e.latlng.lng);
      } else {
        await this.saveNewLocation(e.latlng.lat, e.latlng.lng);
      }
    };
    this.map.on("click", this.mapClickHandler);

    // Listen for Escape key to cancel
    this.escapeHandler = (e) => {
      if (e.key === "Escape") {
        this.exitAddingMode();
      }
    };
    document.addEventListener("keydown", this.escapeHandler);
  }

  exitAddingMode() {
    this.isAddingLocation = false;
    this.addingPoi = false;

    if (this.map) {
      this.map.getContainer().style.cursor = "";

      if (this.mapClickHandler) {
        this.map.off("click", this.mapClickHandler);
        this.mapClickHandler = null;
      }
    }

    if (this.escapeHandler) {
      document.removeEventListener("keydown", this.escapeHandler);
      this.escapeHandler = null;
    }
  }

  async addPoi(lat, lng) {
    const zoom = this.map.getZoom();
    const geoUri = `geo:${lat},${lng}?z=${zoom}`;

    this.exitAddingMode();

    // Reverse geocode to get location name suggestion
    let suggestedTitle = `POI at ${lat.toFixed(4)}, ${lng.toFixed(4)}`;
    try {
      const geocodeResult = await this.reverseGeocode(lat, lng);
      if (geocodeResult?.name) {
        suggestedTitle = geocodeResult.name;
      }
    } catch (e) {
      // Use default title if geocoding fails
    }

    // Build map link with coordinates
    const mapLink = `/member-map?poi=${lat},${lng},${zoom}`;

    // Build template using i18n
    const t = (key) => i18n(`vzekc_map.poi_template.${key}`);
    const template = `${t("location_heading")}
[${t("view_on_map")}](${mapLink})

${t("description_heading")}
${t("description_hint")}

${t("details_heading")}
${t("details_hint")}

${t("contact_heading")}
${t("contact_hint")}

${t("warning")}
`;

    // Use a unique draft key to avoid conflicts with other drafts
    const draftKey = `poi_${Date.now()}`;

    this.composer.open({
      action: Composer.CREATE_TOPIC,
      categoryId: parseInt(this.siteSettings.vzekc_map_poi_category_id, 10),
      draftKey: draftKey,
      title: suggestedTitle,
      topicBody: template,
      skipDraftCheck: true,
    });
  }

  async reverseGeocode(lat, lng) {
    const url = new URL("https://nominatim.openstreetmap.org/reverse");
    url.searchParams.set("lat", lat.toString());
    url.searchParams.set("lon", lng.toString());
    url.searchParams.set("format", "json");
    url.searchParams.set("addressdetails", "1");

    const response = await fetch(url, {
      headers: {
        "Accept-Language": "de,en",
      },
    });

    if (!response.ok) {
      return null;
    }

    const data = await response.json();
    if (data?.address) {
      const parts = [];
      if (data.address.road) parts.push(data.address.road);
      if (data.address.city || data.address.town || data.address.village) {
        parts.push(data.address.city || data.address.town || data.address.village);
      }
      return { name: parts.join(", ") || data.display_name?.split(",").slice(0, 2).join(",") };
    }
    return null;
  }

  async saveNewLocation(lat, lng) {
    const zoom = this.map.getZoom();

    this.isSavingLocation = true;
    this.exitAddingMode();

    try {
      const result = await ajax("/vzekc-map/locations.json", {
        type: "POST",
        data: { lat, lng, zoom },
      });

      // Update local state
      this.updateCurrentUserCoordinates(result.coordinates);
      this.rebuildMarkers();
    } catch (e) {
      popupAjaxError(e);
    } finally {
      this.isSavingLocation = false;
    }
  }

  @action
  async deleteLocation(index) {
    this.dialog.confirm({
      message: i18n("vzekc_map.delete_location_confirm"),
      didConfirm: async () => {
        try {
          const result = await ajax(`/vzekc-map/locations/${index}.json`, {
            type: "DELETE",
          });

          // Update local state
          this.updateCurrentUserCoordinates(result.coordinates);
          this.rebuildMarkers();
        } catch (e) {
          popupAjaxError(e);
        }
      },
    });
  }

  updateCurrentUserCoordinates(newCoordinates) {
    if (!this.currentUser) {
      return;
    }

    // Find current user's location entry
    const userLocIndex = this.locations.findIndex(
      (loc) => loc.user.id === this.currentUser.id
    );

    // Create a new array to trigger Glimmer reactivity
    let updatedLocations = [...this.locations];

    if (newCoordinates.length === 0) {
      // Remove user from locations if no coordinates
      if (userLocIndex >= 0) {
        updatedLocations.splice(userLocIndex, 1);
      }
    } else if (userLocIndex >= 0) {
      // Update existing entry with new object reference
      updatedLocations[userLocIndex] = {
        ...updatedLocations[userLocIndex],
        coordinates: newCoordinates,
      };
    } else {
      // Add new entry
      updatedLocations.push({
        user: {
          id: this.currentUser.id,
          username: this.currentUser.username,
          name: this.currentUser.name,
          avatar_template: this.currentUser.avatar_template,
        },
        coordinates: newCoordinates,
      });
    }

    this.locations = updatedLocations;
    this.hasHomeLocation = newCoordinates.length > 0;
  }

  rebuildMarkers() {
    if (!this.markerCluster) {
      return;
    }
    if (this.focused && this.targetLatLng) {
      this.drawTarget();
      return;
    }
    this.markerCluster.clearLayers();
    this.addMarkers();
  }

  async loadLeaflet() {
    // Return if already loaded
    if (window.L?.markerClusterGroup) {
      return;
    }

    // Load CSS files
    await Promise.all([
      this.loadCSS(LEAFLET_CSS_URL),
      this.loadCSS(MARKER_CLUSTER_CSS_URL),
      this.loadCSS(MARKER_CLUSTER_DEFAULT_CSS_URL),
    ]);

    // Load Leaflet JS first
    if (!window.L) {
      await this.loadScript(LEAFLET_JS_URL);
    }

    // Then load marker cluster plugin
    if (!window.L.markerClusterGroup) {
      await this.loadScript(MARKER_CLUSTER_JS_URL);
    }
  }

  loadCSS(url) {
    return new Promise((resolve, reject) => {
      // Check if already loaded
      if (document.querySelector(`link[href="${url}"]`)) {
        resolve();
        return;
      }

      const link = document.createElement("link");
      link.rel = "stylesheet";
      link.href = url;
      link.onload = resolve;
      link.onerror = () => reject(new Error(`Failed to load CSS: ${url}`));
      document.head.appendChild(link);
    });
  }

  loadScript(url) {
    return new Promise((resolve, reject) => {
      // Check if already loaded
      if (document.querySelector(`script[src="${url}"]`)) {
        resolve();
        return;
      }

      const script = document.createElement("script");
      script.src = url;
      script.onload = resolve;
      script.onerror = () => reject(new Error(`Failed to load script: ${url}`));
      document.head.appendChild(script);
    });
  }

  initializeMap(element) {
    const L = window.L;

    this.map = L.map(element, {
      zoomControl: false, // We'll add it in a different position
    }).setView(this.defaultCenter, this.defaultZoom);

    // Add zoom control to bottom-right
    L.control.zoom({ position: "bottomright" }).addTo(this.map);

    // Add OpenStreetMap tile layer
    L.tileLayer("https://{s}.tile.openstreetmap.org/{z}/{x}/{y}.png", {
      attribution:
        '&copy; <a href="https://www.openstreetmap.org/copyright">OpenStreetMap</a> contributors',
      maxZoom: 19,
    }).addTo(this.map);

    // Initialize marker cluster group with custom cluster icons
    this.markerCluster = L.markerClusterGroup({
      showCoverageOnHover: false,
      maxClusterRadius: 50,
      iconCreateFunction: (cluster) => {
        const count = cluster.getChildCount();
        return L.divIcon({
          html: `<div class="member-map-cluster">${count}</div>`,
          className: "member-map-cluster-icon",
          iconSize: L.point(36, 36),
        });
      },
    });

    if (this.layerMembers) {
      this.map.addLayer(this.markerCluster);
    }

    // Initialize POI cluster group with different style
    this.poiCluster = L.markerClusterGroup({
      showCoverageOnHover: false,
      maxClusterRadius: 50,
      iconCreateFunction: (cluster) => {
        const count = cluster.getChildCount();
        return L.divIcon({
          html: `<div class="poi-map-cluster">${count}</div>`,
          className: "poi-map-cluster-icon",
          iconSize: L.point(36, 36),
        });
      },
    });

    // Use event delegation for delete buttons - captures clicks before marker events
    this.deleteClickHandler = (e) => {
      const deleteBtn = e.target.closest(".member-map-marker-delete");
      if (deleteBtn) {
        e.preventDefault();
        e.stopPropagation();
        e.stopImmediatePropagation();
        const deleteIndex = parseInt(deleteBtn.getAttribute("data-index"), 10);
        this.deleteLocation(deleteIndex);
      }
    };
    element.addEventListener("click", this.deleteClickHandler, true); // Use capture phase
  }

  addMarkers() {
    // While focused on a target, showTarget draws the relevant members itself
    if (this.focused) {
      return;
    }
    const L = window.L;
    const markerColor = MARKER_COLORS.member;
    const currentUserId = this.currentUser?.id;

    this.locations.forEach((location) => {
      const user = location.user;
      const coordinates = location.coordinates || [];
      const userUrl = getURL(`/u/${user.username}`);
      const isOwnMarker = user.id === currentUserId;

      coordinates.forEach((coord, index) => {
        // Create custom icon with @username (and delete button for own markers)
        // Using inline SVG path for the X icon since <use> doesn't work in dynamic HTML
        const deleteButton = isOwnMarker
          ? `<span class="member-map-marker-delete" data-index="${index}" title="${i18n("vzekc_map.delete_location")}"><svg viewBox="0 0 10 10" xmlns="http://www.w3.org/2000/svg"><path d="M1 1l8 8M9 1l-8 8" stroke="currentColor" stroke-width="2" stroke-linecap="round"/></svg></span>`
          : "";

        const markerIcon = L.divIcon({
          className: `member-map-marker ${isOwnMarker ? "member-map-marker-own" : ""}`,
          html: `
            <div class="member-map-marker-label" style="background-color: ${markerColor}">
              @${this.escapeHtml(user.username)}
              ${deleteButton}
              <span class="member-map-marker-arrow" style="border-top-color: ${markerColor}"></span>
            </div>
          `,
          iconSize: null,
          iconAnchor: [0, 0],
        });

        const marker = L.marker([coord.lat, coord.lng], { icon: markerIcon });

        // Handle click events - delete button clicks are handled by event delegation
        marker.on("click", (e) => {
          // Don't navigate if in adding mode
          if (this.isAddingLocation) {
            return;
          }

          // Don't navigate if click was on delete button (handled by delegation)
          if (e.originalEvent.target.closest(".member-map-marker-delete")) {
            return;
          }

          // Navigate to user profile
          window.location.href = userUrl;
        });

        this.markerCluster.addLayer(marker);
      });
    });
  }

  // Escape HTML to prevent XSS in marker labels
  escapeHtml(text) {
    const div = document.createElement("div");
    div.textContent = text;
    return div.innerHTML;
  }

  <template>
    <div class="member-map-container {{if this.isAddingLocation 'adding-mode'}}">
      {{#if this.targetInfo}}
        <div class="member-map-target-info">
          {{icon "location-dot"}}
          <div class="member-map-target-text">
            <span class="member-map-target-label">{{this.targetInfo.label}}</span>
            {{#if this.targetInfo.notFound}}
              <span>{{i18n "vzekc_map.target.not_found"}}</span>
            {{else if this.targetInfo.lookupFailed}}
              <span>{{i18n "vzekc_map.target.lookup_failed"}}</span>
            {{else}}
              {{#if this.targetInfo.ownDistance}}
                <span>{{i18n
                    "vzekc_map.target.distance_from"
                    distance=this.targetInfo.ownDistance
                    home=this.targetInfo.ownHomeName
                  }}</span>
              {{else if this.targetInfo.ownMissing}}
                <span>{{i18n "vzekc_map.target.no_home_location"}}</span>
              {{/if}}
              {{#if this.targetInfo.members}}
                <ul class="member-map-target-members">
                  {{#each this.targetInfo.members as |member|}}
                    <li>
                      <a href={{getURL (concat "/u/" member.username)}}>@{{member.username}}</a>:
                      {{#if member.distance}}
                        {{member.distance}}
                      {{else}}
                        {{i18n "vzekc_map.target.member_without_location"}}
                      {{/if}}
                    </li>
                  {{/each}}
                </ul>
              {{/if}}
            {{/if}}
          </div>
          <button
            type="button"
            class="member-map-target-close"
            title={{i18n "vzekc_map.target.dismiss"}}
            {{on "click" this.dismissTargetInfo}}
          >
            {{icon "xmark"}}
          </button>
        </div>
      {{/if}}

      {{#if this.loading}}
        <div class="member-map-loading">
          {{icon "spinner" class="spinner"}}
          {{i18n "vzekc_map.loading"}}
        </div>
      {{/if}}

      {{#if this.error}}
        <div class="member-map-error">
          {{i18n "vzekc_map.errors.load_failed"}}: {{this.error}}
        </div>
      {{/if}}

      {{#if this.isAddingLocation}}
        <div class="member-map-adding-hint">
          {{icon "location-crosshairs"}}
          {{#if this.addingPoi}}
            {{i18n "vzekc_map.click_to_add_poi"}}
          {{else}}
            {{i18n "vzekc_map.click_to_add"}}
          {{/if}}
        </div>
      {{/if}}

      {{#if this.isSavingLocation}}
        <div class="member-map-saving-hint">
          {{icon "spinner" class="spinner"}}
          {{i18n "vzekc_map.saving_location"}}
        </div>
      {{/if}}

      <div class="member-map-toolbar">
        <div class="member-map-search">
          <div class="member-map-search-input-wrapper">
            {{icon "magnifying-glass" class="search-icon"}}
            <input
              type="text"
              class="member-map-search-input"
              placeholder={{i18n "vzekc_map.search_placeholder"}}
              value={{this.searchQuery}}
              autocomplete="off"
              {{on "input" this.onSearchInput}}
              {{on "focus" this.onSearchFocus}}
              {{on "keydown" this.onSearchKeydown}}
            />
            {{#if this.isSearching}}
              {{icon "spinner" class="spinner search-spinner"}}
            {{/if}}
          </div>
          {{#if this.showSearchResults}}
            <div class="member-map-search-results">
              {{#if this.searchResults.length}}
                {{#each this.searchResults as |result|}}
                  <button
                    type="button"
                    class="member-map-search-result"
                    {{on "click" (fn this.selectSearchResult result)}}
                  >
                    {{#if (eq result.type "member")}}
                      {{icon "user"}}
                    {{else if (eq result.type "poi")}}
                      {{icon "map-pin"}}
                    {{else}}
                      {{icon "map-marker-alt"}}
                    {{/if}}
                    <div class="search-result-text">
                      <span class="search-result-label">{{result.label}}</span>
                      {{#if result.sublabel}}
                        <span class="search-result-sublabel">{{result.sublabel}}</span>
                      {{/if}}
                    </div>
                  </button>
                {{/each}}
              {{else if (not this.isSearching)}}
                <div class="member-map-search-no-results">
                  {{i18n "vzekc_map.search_no_results"}}
                </div>
              {{/if}}
            </div>
          {{/if}}
        </div>

        <div class="member-map-controls">
          <DButton
            @action={{this.toggleHelpOverlay}}
            @icon="circle-question"
            @title="vzekc_map.help.show"
            class="btn-default member-map-control-btn"
          />
          {{#if this.poiEnabled}}
            <div class="member-map-layer-container">
              <DButton
                @action={{this.toggleLayerMenu}}
                @icon="layer-group"
                @title="vzekc_map.layers"
                class="btn-default member-map-control-btn"
              />
              {{#if this.showLayerMenu}}
                <div class="member-map-layer-menu">
                  <label class="member-map-layer-option">
                    <input
                      type="checkbox"
                      checked={{this.layerMembers}}
                      {{on "change" this.toggleMemberLayer}}
                    />
                    <span>{{i18n "vzekc_map.layer_members"}}</span>
                  </label>
                  <label class="member-map-layer-option">
                    <input
                      type="checkbox"
                      checked={{this.layerPois}}
                      {{on "change" this.togglePoiLayer}}
                    />
                    <span>{{i18n "vzekc_map.layer_pois"}}</span>
                  </label>
                </div>
              {{/if}}
            </div>
          {{/if}}
          <DButton
            @action={{this.resetView}}
            @icon="globe"
            @title="vzekc_map.reset_view"
            class="btn-default member-map-control-btn"
          />
          <div class="member-map-home-container">
            <DButton
              @action={{this.goToHome}}
              @icon="house"
              @title={{if this.hasHomeLocation "vzekc_map.go_home" "vzekc_map.go_home_disabled"}}
              @disabled={{not this.hasHomeLocation}}
              class="btn-default member-map-control-btn"
            />
            {{#if this.showLocationPicker}}
              <div class="member-map-location-picker">
                {{#each this.currentUserLocations as |location index|}}
                  <button
                    type="button"
                    class="member-map-location-option"
                    {{on "click" (fn this.selectLocation location)}}
                  >
                    {{icon "map-marker-alt"}}
                    <span class="location-name">{{this.getLocationDisplayName location}}</span>
                  </button>
                {{/each}}
              </div>
            {{/if}}
          </div>
          <div class="member-map-add-container">
            <DButton
              @action={{this.toggleAddMenu}}
              @icon={{if this.isAddingLocation "xmark" "plus"}}
              @title={{if this.isAddingLocation "vzekc_map.cancel_add" "vzekc_map.add_location"}}
              class="btn-default member-map-control-btn {{if this.isAddingLocation 'is-adding'}}"
            />
            {{#if (and this.showAddMenu this.poiEnabled)}}
              <div class="member-map-add-menu">
                <button
                  type="button"
                  class="member-map-add-option"
                  {{on "click" this.startAddHomeLocation}}
                >
                  {{icon "house"}}
                  <span>{{i18n "vzekc_map.add_home_location"}}</span>
                </button>
                <button
                  type="button"
                  class="member-map-add-option"
                  {{on "click" this.startAddPoi}}
                >
                  {{icon "map-pin"}}
                  <span>{{i18n "vzekc_map.add_poi"}}</span>
                </button>
              </div>
            {{/if}}
          </div>
        </div>
      </div>

      <div
        class="member-map-canvas"
        {{didInsert this.setupMap}}
        {{willDestroy this.destroyMap}}
      ></div>

      {{#if this.showHelpOverlay}}
        <div class="member-map-help-overlay" {{on "click" this.closeHelpOverlay}}>
          <div class="member-map-help-modal" {{on "click" this.stopPropagation}}>
            <button type="button" class="member-map-help-close" {{on "click" this.closeHelpOverlay}}>
              {{icon "xmark"}}
            </button>
            <h3>{{i18n "vzekc_map.help.title"}}</h3>
            <ul>
              <li>{{i18n "vzekc_map.help.view"}}</li>
              <li>{{i18n "vzekc_map.help.search"}}</li>
              <li>{{i18n "vzekc_map.help.add"}}</li>
              <li>{{i18n "vzekc_map.help.delete"}}</li>
              <li>{{i18n "vzekc_map.help.home"}}</li>
            </ul>
          </div>
        </div>
      {{/if}}
    </div>
  </template>
}
