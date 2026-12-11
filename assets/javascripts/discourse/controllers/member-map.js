import Controller from "@ember/controller";

export default class MemberMapController extends Controller {
  queryParams = ["poi", "target", "target_label"];
  poi = null;
  target = null;
  target_label = null;
}
