// Creates the CoreBluetooth central (with its restore identifier) inside didFinishLaunching,
// so iOS can hand restored BLE state to the app on background relaunch — before any JS/scene exists.
const { withAppDelegate } = require('expo/config-plugins');

module.exports = function withCarBoot(config) {
  return withAppDelegate(config, (cfg) => {
    let src = cfg.modResults.contents;
    if (!src.includes('JuniorCarCore.shared.boot()')) {
      const anchor = 'return super.application(application, didFinishLaunchingWithOptions: launchOptions)';
      if (!src.includes(anchor)) throw new Error('withCarBoot: AppDelegate anchor not found');
      src = src.replace(anchor, 'JuniorCarCore.shared.boot()\n    ' + anchor);
    }
    cfg.modResults.contents = src;
    return cfg;
  });
};
