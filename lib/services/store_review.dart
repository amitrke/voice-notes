import 'package:in_app_review/in_app_review.dart';

/// Shows the store's own rating sheet. False where there is none to show, such
/// as a sideloaded build. The store decides whether it actually appears, and
/// does not say.
Future<bool> requestStoreReview() async {
  try {
    final review = InAppReview.instance;
    if (!await review.isAvailable()) return false;
    await review.requestReview();
    return true;
  } catch (_) {
    return false;
  }
}
