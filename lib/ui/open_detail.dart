typedef _OpenWithTitle = void Function(String, String, {required String title});

extension DetailNavigation on void Function(String, String) {
  void openWork(String provider, String id, String title) {
    if (this case _OpenWithTitle open) {
      open(provider, id, title: title);
    } else {
      this(provider, id);
    }
  }
}
