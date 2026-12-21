abstract interface class DesktopTransport {
  void key(int code, bool down);
  void pointer(int mask, int x, int y);
  void close();
}
