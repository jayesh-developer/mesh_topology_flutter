import 'package:flutter/material.dart';

class ChatAvatar extends StatelessWidget {
  const ChatAvatar({super.key, this.name, this.icon, this.radius = 20});

  final String? name;
  final IconData? icon;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final displayName = name?.trim();
    return CircleAvatar(
      radius: radius,
      backgroundColor: colors.primaryContainer,
      foregroundColor: colors.onPrimaryContainer,
      child: icon != null || displayName == null || displayName.isEmpty
          ? Icon(icon ?? Icons.person_outline, size: radius)
          : Text(
              displayName.characters.first.toUpperCase(),
              style: TextStyle(
                fontSize: radius * .78,
                fontWeight: FontWeight.w700,
              ),
            ),
    );
  }
}
