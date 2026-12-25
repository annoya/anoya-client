import 'dart:convert';

import 'package:cryptography/cryptography.dart';

class WgKeyPair {
  const WgKeyPair({required this.privateKey, required this.publicKey});

  final String privateKey;
  final String publicKey;
}

Future<WgKeyPair> generateWgKeyPair() async {
  final algorithm = X25519();
  final pair = await algorithm.newKeyPair();
  final priv = await pair.extractPrivateKeyBytes();
  final pub = (await pair.extractPublicKey()).bytes;
  return WgKeyPair(
    privateKey: base64.encode(priv),
    publicKey: base64.encode(pub),
  );
}
