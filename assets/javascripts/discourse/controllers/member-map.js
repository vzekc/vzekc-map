import Controller from "@ember/controller";

export default class MemberMapController extends Controller {
  queryParams = ["poi", "target", "target_label", "target_at", "members"];
  poi = null;
  target = null;
  target_label = null;
  target_at = null;
  members = null;
}
