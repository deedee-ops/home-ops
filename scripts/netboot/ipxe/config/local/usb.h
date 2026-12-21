/*
 * No native USB host controller drivers. Under UEFI iPXE has no keyboard driver of its own and reads the
 * firmware's console; binding xHCI/EHCI/UHCI takes the controller (and the keyboard) away from the firmware.
 * Seen on a NUC8BEB: menu shown, keyboard dead.
 */
#undef USB_HCD_XHCI
#undef USB_HCD_EHCI
#undef USB_HCD_UHCI
