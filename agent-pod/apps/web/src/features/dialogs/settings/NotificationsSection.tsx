import { useEffect, useState } from 'react';
import { BellRing, Send, Smartphone, X } from 'lucide-react';
import { PRODUCT_NAME, relativeTime, type PushDevice } from '@pod/protocol';
import { guard } from '../../../lib/actions.ts';
import { api } from '../../../lib/api.ts';
import { isDesktopShell, useAsync, useNow } from '../../../lib/hooks.ts';
import { notificationsSupported, requestNotificationPermission } from '../../../lib/notifications.ts';
import { currentPushSubscription, disablePush, enablePush, pushNeedsHomeScreen, pushSupported } from '../../../lib/push.ts';
import { data, useData } from '../../../state/store.ts';
import { notifyOnPatch, togglePatch, type NotifyEvent } from '../logic/settings.ts';
import { Note, SectionLabel, SwitchRow } from '../parts.tsx';
import { TextSetting } from './controls.tsx';
import { saveSettings } from './save.ts';

type Permission = NotificationPermission | 'unsupported';

function readPermission(): Permission {
  return notificationsSupported() ? Notification.permission : 'unsupported';
}

const PERMISSION_TEXT: Record<Permission, string> = {
  granted: 'Allowed in this browser',
  default: 'Not allowed yet in this browser',
  denied: 'Blocked in this browser',
  unsupported: 'This browser has no notifications',
};

const EVENTS: { id: NotifyEvent; label: string; hint: string }[] = [
  { id: 'waiting', label: 'Waiting for reply', hint: 'A session asks a question or needs a permission.' },
  { id: 'completed', label: 'Completed', hint: 'A session finished its turn.' },
  { id: 'error', label: 'Error', hint: 'A session failed.' },
];

/**
 * Why this browser has no push switch. An insecure origin is the common one:
 * the daemon's plain http addresses give the page no service worker at all.
 */
function PushUnavailable() {
  const insecure = typeof window !== 'undefined' && !window.isSecureContext;
  return (
    <>
      <SectionLabel>Push to this device</SectionLabel>
      <div className="dlg-rows">
        <SwitchRow
          label="Push notifications on this device"
          hint={
            insecure
              ? `Push needs the https address of this Mac, because browsers give notifications to secure pages only. Turn on Tailscale https under Remote access, then open ${PRODUCT_NAME} from that address and pair again.`
              : 'This browser has no Web Push. Chrome, Edge, Firefox and Safari 16.4 or newer have it.'
          }
          checked={false}
          disabled
          onChange={() => {}}
        />
      </div>
    </>
  );
}

/**
 * Push to this device and the list of every device that asked for it. Where
 * the browser cannot do push, it says so instead of showing nothing.
 */
function PushRows() {
  const supported = pushSupported();
  const needsHomeScreen = pushNeedsHomeScreen();
  const [subscribed, setSubscribed] = useState<boolean | null>(null);
  const [working, setWorking] = useState(false);
  const [testing, setTesting] = useState(false);
  const devices = useAsync(() => (supported ? api.push.info() : Promise.resolve(null)), [supported]);
  const now = useNow();

  useEffect(() => {
    let cancelled = false;
    void currentPushSubscription().then((subscription) => {
      if (!cancelled) setSubscribed(subscription !== null);
    });
    return () => {
      cancelled = true;
    };
  }, []);

  const toggle = async (on: boolean) => {
    setWorking(true);
    if (on) {
      const result = await enablePush();
      if (result.ok) {
        setSubscribed(true);
        data().toast('success', 'This device gets push notifications now');
      } else if (result.reason === 'denied') {
        data().toast('warn', `Notifications are blocked for ${PRODUCT_NAME} in this browser`);
      } else {
        data().toast('error', result.detail ? `Could not subscribe: ${result.detail}` : 'Could not subscribe this device');
      }
    } else {
      await disablePush();
      setSubscribed(false);
    }
    setWorking(false);
    devices.reload();
  };

  const remove = async (device: PushDevice) => {
    // The daemon only knows endpoints; the own device goes through the browser as well.
    const own = await currentPushSubscription();
    const info = devices.data;
    const ownDevice = own && info ? info.devices.find((entry) => entry.id === device.id && subscribed) : null;
    if (ownDevice && own) {
      await disablePush();
      setSubscribed(false);
    } else {
      // Another device: forget it here. Its browser keeps a dead subscription that never fires.
      data().toast('info', `${device.label} will stop getting pushes once its subscription is removed on that device too`);
    }
    devices.reload();
  };

  const test = async () => {
    setTesting(true);
    const ok = await guard(api.push.test(), 'Test push not sent');
    if (ok) data().toast('success', 'Test notification sent');
    setTesting(false);
  };

  if (!supported && !needsHomeScreen) return <PushUnavailable />;
  const list = devices.data?.devices ?? [];

  return (
    <>
      <SectionLabel>Push to this device</SectionLabel>
      <div className="dlg-rows">
        <SwitchRow
          label="Push notifications on this device"
          hint={
            needsHomeScreen
              ? `On iPhone and iPad this works for the Home Screen app only: open ${PRODUCT_NAME} from its icon, then turn this on.`
              : `A notification arrives even when ${PRODUCT_NAME} is closed. The webhook settings and the events below apply to it too.`
          }
          checked={subscribed === true}
          disabled={working || subscribed === null || needsHomeScreen}
          onChange={(value) => void toggle(value)}
        />
        {list.length ? (
          <div className="dlg-row dlg-row-wide">
            <div className="dlg-row-text">
              <span className="dlg-row-label">Devices</span>
              <span className="dlg-row-hint">Every device that asked for pushes from {PRODUCT_NAME}.</span>
            </div>
            <div className="dlg-row-control dlg-push-devices">
              {list.map((device) => (
                <div key={device.id} className="dlg-push-device">
                  <Smartphone size={13} aria-hidden="true" />
                  <span className="truncate">{device.label}</span>
                  <span className="dlg-push-meta truncate">
                    {device.service}
                    {device.lastSentAt ? ` · last push ${relativeTime(device.lastSentAt, now)} ago` : ''}
                  </span>
                  <button
                    type="button"
                    className="icon-btn sm"
                    aria-label={`Forget ${device.label}`}
                    title="Forget this device"
                    onClick={() => void remove(device)}
                  >
                    <X size={13} />
                  </button>
                </div>
              ))}
              <button type="button" className="btn sec sm" disabled={testing} onClick={() => void test()}>
                {testing ? <span className="spinner" aria-hidden="true" /> : <Send size={12} aria-hidden="true" />}
                Send a test to every device
              </button>
            </div>
          </div>
        ) : null}
      </div>
      <Note tone="info">
        Pushes travel through the push service of the browser maker (Apple or Google), encrypted for the device alone.
        Only a title and one short line go out, with file paths and addresses removed, the same as for the webhook.
      </Note>
    </>
  );
}

export function NotificationsSection() {
  const settings = useData((s) => s.settings);
  const [permission, setPermission] = useState<Permission>(readPermission);
  const [asking, setAsking] = useState(false);
  const desktop = isDesktopShell();

  const ask = async () => {
    setAsking(true);
    try {
      setPermission(await requestNotificationPermission());
    } catch {
      setPermission(readPermission());
    } finally {
      setAsking(false);
    }
  };

  const insecure = typeof window !== 'undefined' && !window.isSecureContext;

  return (
    <>
      <SectionLabel>In this browser</SectionLabel>
      <div className="dlg-rows">
        <SwitchRow
          label="Browser notifications"
          hint="A notification when a session needs you while this tab is in the background."
          checked={settings.desktopNotifications}
          onChange={(value) => void saveSettings(togglePatch(settings, 'desktopNotifications', value))}
        />
        <div className="dlg-row">
          <div className="dlg-row-text">
            <span className="dlg-row-label">Permission</span>
            <span className="dlg-row-hint" data-permission={permission}>
              {PERMISSION_TEXT[permission]}
              {permission === 'denied' && !insecure ? '. Allow notifications for this site in the browser settings.' : ''}
              {permission !== 'granted' && insecure ? '. Browsers allow them only on https or on localhost.' : ''}
            </span>
          </div>
          <div className="dlg-row-control">
            {permission === 'default' ? (
              <button type="button" className="btn sec sm" disabled={asking} onClick={() => void ask()}>
                <BellRing size={12} aria-hidden="true" />
                Allow notifications
              </button>
            ) : null}
          </div>
        </div>
      </div>
      <Note tone="info">
        {desktop
          ? 'This is the desktop app: it shows native notifications, so the browser switch above has no effect here.'
          : 'The desktop app shows native notifications by itself and does not use this switch.'}
      </Note>

      <PushRows />

      <SectionLabel>Webhook</SectionLabel>
      <div className="dlg-rows">
        <TextSetting
          settingKey="notifyWebhookUrl"
          label="Webhook URL"
          hint={`${PRODUCT_NAME} POSTs a small JSON message here when a session needs attention, so it can be forwarded to a phone push service. Empty turns it off.`}
          placeholder="https://example.com/hooks/pod"
          inputMode="url"
          mono
        />
      </div>

      <SectionLabel>Notify when a session is</SectionLabel>
      <div className="dlg-rows">
        {EVENTS.map((event) => (
          <SwitchRow
            key={event.id}
            label={event.label}
            hint={event.hint}
            checked={settings.notifyOn[event.id]}
            onChange={(value) => void saveSettings(notifyOnPatch(settings.notifyOn, event.id, value))}
          />
        ))}
      </div>
    </>
  );
}
