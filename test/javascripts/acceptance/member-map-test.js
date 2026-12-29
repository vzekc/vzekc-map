import { visit } from "@ember/test-helpers";
import { test } from "qunit";
import sinon from "sinon";
import { acceptance } from "discourse/tests/helpers/qunit-helpers";
import { i18n } from "discourse-i18n";

const POI = {
  topic_id: 42,
  title: "Computermuseum",
  slug: "computermuseum",
  coordinates: { lat: 55.65, lng: 12.08, zoom: 15, name: null },
  user: { id: 1, username: "eviltrout", avatar_template: "" },
};

/**
 * Leaflet stand-in that records the layers held by each cluster group
 *
 * @returns {Object} the fake `L` with its cluster groups in `clusters`
 */
function fakeLeaflet() {
  const chainable = (methods = {}) =>
    new Proxy(methods, {
      get(target, name, receiver) {
        // Not a thenable, so that promises can resolve to it
        if (name === "then") {
          return undefined;
        }
        return name in target ? target[name] : () => receiver;
      },
    });

  const clusters = [];
  return {
    clusters,
    map: (element) =>
      chainable({
        getContainer: () => element,
        getCenter: () => ({ lat: 51, lng: 10 }),
        getZoom: () => 6,
      }),
    control: { zoom: () => chainable() },
    tileLayer: () => chainable(),
    layerGroup: () => chainable(),
    polyline: () => chainable(),
    marker: () => chainable(),
    divIcon: (options) => options,
    point: (x, y) => ({ x, y }),
    latLng: (lat, lng) => ({ lat, lng, distanceTo: () => 1000 }),
    latLngBounds: (bounds) => bounds,
    markerClusterGroup: () => {
      const layers = [];
      clusters.push(layers);
      return chainable({
        addLayer: (layer) => layers.push(layer),
        clearLayers: () => layers.splice(0),
      });
    },
  };
}

acceptance("Member map", function (needs) {
  needs.user();
  needs.settings({
    vzekc_map_enabled: true,
    vzekc_map_poi_enabled: true,
    vzekc_map_poi_category_id: "1",
  });

  needs.pretender((server, helper) => {
    server.get("/vzekc-map/has-new-content.json", () =>
      helper.response({ has_new: false })
    );
    server.get("/vzekc-map/locations.json", () =>
      helper.response({
        locations: [],
        user_changes: [],
        poi_changes: [],
        last_visit: null,
      })
    );
    server.get("/vzekc-map/pois.json", () => helper.response({ pois: [POI] }));
  });

  needs.hooks.beforeEach(function () {
    this.originalLeaflet = window.L;
    window.L = this.leaflet = fakeLeaflet();
    this.fetch = sinon
      .stub(window, "fetch")
      .callsFake(async () => new Response("[]", { status: 200 }));
  });

  needs.hooks.afterEach(function () {
    window.L = this.originalLeaflet;
  });

  const poiMarkers = (context) => context.leaflet.clusters[1];

  test("without a target it shows no banner and every POI once", async function (assert) {
    await visit("/member-map");

    assert.dom(".member-map-page").exists();
    assert.dom(".member-map-target-info").doesNotExist();
    assert.true(this.fetch.notCalled, "no place is looked up");
    assert.strictEqual(poiMarkers(this).length, 1);
  });

  test("an unknown target is reported and every POI is shown once", async function (assert) {
    await visit("/member-map?target=Nirgendwo");

    assert.dom(".member-map-target-info").includesText("Nirgendwo");
    assert
      .dom(".member-map-target-info")
      .includesText(i18n("vzekc_map.target.not_found"));
    assert.strictEqual(poiMarkers(this).length, 1);
  });

  test("a target with a position is shown without POIs", async function (assert) {
    await visit(
      "/member-map?target=69502%20Hemsbach&target_label=Abholort&target_at=49.59,8.65"
    );

    assert.dom(".member-map-target-info").includesText("Abholort");
    assert.true(this.fetch.notCalled, "no place is looked up");
    assert.strictEqual(poiMarkers(this).length, 0);
  });
});
