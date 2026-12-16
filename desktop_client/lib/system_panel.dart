part of 'main.dart';

/// The Dock gear and the sidebar share the same server settings.
class _SystemPanel extends StatefulWidget {
  const _SystemPanel({
    super.key,
    required this.active,
    required this.servers,
    required this.api,
  });

  final ServerProfile? active;
  final List<ServerProfile> servers;
  final ServerApi? api;

  @override
  State<_SystemPanel> createState() => _SystemPanelState();
}

class _SystemPanelState extends State<_SystemPanel> {
  String? selectedId;
  bool ports = false;
  bool openedPorts = false;

  @override
  Widget build(BuildContext context) {
    final server =
        widget.active ??
        widget.servers.where((s) => s.id == selectedId).firstOrNull ??
        widget.servers.firstOrNull;
    final api = widget.api;
    if (server == null) {
      return const Center(child: _UiLabel('请先在「我的服务器」添加服务器，再查看 MCP 地址。'));
    }

    String name(ServerProfile s) =>
        s.name.isEmpty ? Uri.parse(s.origin).authority : s.name;
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 12, 18, 4),
      child: Column(
        children: [
          Row(
            children: [
              SegmentedButton<bool>(
                showSelectedIcon: false,
                style: const ButtonStyle(visualDensity: VisualDensity.compact),
                segments: [
                  const ButtonSegment(
                    value: false,
                    icon: Icon(Icons.link, size: 17),
                    label: _UiLabel('MCP 接入'),
                  ),
                  ButtonSegment(
                    value: true,
                    enabled: api != null,
                    icon: const Icon(Icons.dns_outlined, size: 16),
                    label: const _UiLabel('SSH 与端口'),
                  ),
                ],
                selected: {ports},
                onSelectionChanged: (s) => setState(() {
                  ports = s.first;
                  openedPorts |= ports;
                }),
              ),
              const SizedBox(width: 20),
              Expanded(
                child: Align(
                  alignment: Alignment.centerRight,
                  child: api != null
                      ? Text(
                          name(server),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        )
                      : ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 270),
                          child: DropdownButton<String>(
                            value: server.id,
                            isExpanded: true,
                            isDense: true,
                            items: [
                              for (final s in widget.servers)
                                DropdownMenuItem(
                                  value: s.id,
                                  child: Text(
                                    name(s),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                            ],
                            onChanged: (id) => setState(() => selectedId = id),
                          ),
                        ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Expanded(
            // Port inspection runs remote commands. Only start it on request.
            child: IndexedStack(
              sizing: StackFit.expand,
              index: ports ? 1 : 0,
              children: [
                SingleChildScrollView(
                  key: ValueKey(server.origin),
                  padding: const EdgeInsets.only(top: 4, bottom: 16),
                  child: McpAccessDialog._inline(server: server, api: api),
                ),
                if (openedPorts && api != null) PortsPanel(api: api),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
