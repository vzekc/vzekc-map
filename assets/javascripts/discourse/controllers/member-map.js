import Controller from "@ember/controller";

export default class MemberMapController extends Controller {
  // The target parameter is held in targetPlace because Ember sets the target
  // property of every controller to the router
  queryParams = [
    "poi",
    { targetPlace: "target" },
    "target_label",
    "target_at",
    "members",
  ];
  poi = null;
  targetPlace = null;
  target_label = null;
  target_at = null;
  members = null;
}
