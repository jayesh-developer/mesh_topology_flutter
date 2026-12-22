import 'package:flutter/material.dart';
import 'package:mesh_topology_flutter/mesh_topology_flutter.dart';

import '../../application/mesh_distances.dart';
import 'chat_avatar.dart';

class MeshPeersSheet extends StatefulWidget {
  const MeshPeersSheet({
    super.key,
    required this.peers,
    required this.localId,
    required this.distances,
    required this.onShareLocation,
    required this.sharingLocation,
    this.locationError,
  });

  final List<({MeshNode node, int? relayCount, int? rssi})> peers;

  final String? localId;
  final MeshDistances distances;
  final VoidCallback? onShareLocation;
  final bool sharingLocation;
  final String? locationError;

  @override
  State<MeshPeersSheet> createState() => _MeshPeersSheetState();
}

class _MeshPeersSheetState extends State<MeshPeersSheet> {
  String? _referenceId;

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final localId = widget.localId;
    final shared =
        localId != null && widget.distances.hasLocation(localId, now);
    final names = {
      ?localId: 'You',
      for (final peer in widget.peers) peer.node.id: peer.node.name,
    };
    final reference = names.containsKey(_referenceId)
        ? _referenceId
        : widget.localId;
    final entries = names.entries.where((entry) => entry.key != reference);
    return SafeArea(
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * .73,
        child: DefaultTabController(
          length: 2,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 0, 24, 10),
                child: Text(
                  'Mesh peers',
                  style: Theme.of(context).textTheme.headlineSmall,
                ),
              ),
              const TabBar(
                tabs: [
                  Tab(text: 'Devices'),
                  Tab(text: 'Distances'),
                ],
              ),
              Expanded(
                child: TabBarView(
                  children: [
                    ListView(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                      children: [
                        if (widget.peers.isEmpty)
                          const ListTile(
                            title: Text('No devices heard recently.'),
                          ),
                        for (final peer in widget.peers)
                          ListTile(
                            leading: ChatAvatar(name: peer.node.name),
                            title: Text(peer.node.name),
                            subtitle: Text(
                              _status(
                                peer.relayCount,
                                peer.rssi,
                                peer.node.connectionType,
                              ),
                            ),
                            trailing: const Icon(Icons.chat_bubble_outline),
                            onTap: () => Navigator.pop(context, peer.node.id),
                          ),
                      ],
                    ),
                    ListView(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                      children: [
                        const ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text('Compare two devices'),
                          subtitle: Text(
                            'Both devices must share a recent location. Mesh members can use it for up to 2 minutes.',
                          ),
                        ),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: FilledButton.tonalIcon(
                            onPressed: widget.onShareLocation,
                            icon: const Icon(Icons.my_location),
                            label: Text(
                              widget.sharingLocation
                                  ? 'Getting location…'
                                  : shared
                                  ? 'Refresh my shared location'
                                  : 'Share my location',
                            ),
                          ),
                        ),
                        if (widget.locationError case final error?)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            child: Text(
                              error,
                              style: TextStyle(
                                color: Theme.of(context).colorScheme.error,
                              ),
                            ),
                          ),
                        if (names.length > 1 && reference != null) ...[
                          const SizedBox(height: 12),
                          ListTile(
                            contentPadding: EdgeInsets.zero,
                            title: const Text('Distance from'),
                            subtitle: DropdownButton<String>(
                              isExpanded: true,
                              value: reference,
                              items: [
                                for (final entry in names.entries)
                                  DropdownMenuItem(
                                    value: entry.key,
                                    child: Text(
                                      entry.value,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                              ],
                              onChanged: (value) =>
                                  setState(() => _referenceId = value),
                            ),
                          ),
                          for (final entry in entries)
                            ListTile(
                              contentPadding: EdgeInsets.zero,
                              leading: ChatAvatar(
                                name: entry.value,
                                radius: 17,
                              ),
                              title: Text(entry.value),
                              subtitle: Text(
                                _distanceLabel(reference, entry.key, now),
                              ),
                            ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _distanceLabel(String reference, String peer, DateTime now) {
    final distance = widget.distances.distance(reference, peer, now);
    if (distance == null) return 'Waiting for shared locations';
    final meters = distance.meters;
    final amount = meters < 1000
        ? '${meters.round()} m'
        : '${(meters / 1000).toStringAsFixed(2)} km';
    return 'About $amount · location accuracy ~${distance.accuracy.round()} m';
  }

  String _status(int? relays, int? rssi, TransportType? via) {
    if (relays == null) return 'Recently seen';
    if (relays > 0) return relays == 1 ? 'Via 1 relay' : 'Via $relays relays';
    if (via == TransportType.lan) return 'Direct Wi-Fi';
    if (rssi == null) return 'Direct Bluetooth';
    final strength = rssi >= -60
        ? 'Strong'
        : rssi >= -78
        ? 'Moderate'
        : 'Weak';
    return 'Direct Bluetooth · $strength signal ($rssi dBm)';
  }
}
