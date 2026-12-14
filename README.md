# Deck

Turns an iPad or iPhone into a button panel, trackpad and keyboard for a Windows PC.

This is the iPad / iPhone app (Swift). GitHub builds it into an unsigned .ipa on every change:
https://github.com/ray05real/ipad-deck/releases/latest/download/Deck.ipa

It works with the Deck program on the PC:
- A device is added by scanning a QR code on the PC. The code works once, for a few minutes. The device then makes its
  own 256-bit key, which stays on the device.
- The PC only listens to devices on its list. Everything is encrypted with AES-256-GCM, and messages can't be replayed.
- What you copied on the device is only read when you press the button that pastes it on the PC.
- The panel itself comes from the PC over that connection, so it can be improved without installing the app again.
