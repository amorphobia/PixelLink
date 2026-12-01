#import "GeneratedPluginRegistrant.h"
#import <ImageCaptureCore/ImageCaptureCore.h>

// The SDK declares these NSString constants as typed enums. Keep their
// original declarations here so that both comparisons use the SDK's values.
NS_INLINE BOOL PLIsUSBCamera(ICDevice *device) {
  return [device.transportType isEqualToString:ICTransportTypeUSB] ||
         (!device.transportType.length && device.usbVendorID > 0 && device.usbProductID > 0);
}

NS_INLINE NSDictionary<ICCameraItemThumbnailOption, id> *PLThumbnailOptions(NSInteger pixels) {
  return @{ICImageSourceThumbnailMaxPixelSize: @(pixels)};
}

NS_INLINE BOOL PLCanSendPTP(ICCameraDevice *camera) {
  return [camera.capabilities containsObject:ICCameraDeviceCanAcceptPTPCommands];
}

NS_INLINE BOOL PLCanUseBodyShutter(ICCameraDevice *camera) {
  return [camera.capabilities containsObject:ICCameraDeviceCanTakePictureUsingShutterReleaseOnCamera];
}
