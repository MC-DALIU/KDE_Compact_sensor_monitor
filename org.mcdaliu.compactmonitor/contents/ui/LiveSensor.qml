/*
    SPDX-FileCopyrightText: 2026 mcdaliu

    SPDX-License-Identifier: GPL-2.0-or-later
*/

import QtQuick

import org.kde.ksysguard.sensors as Sensors

/*!
    One sensor and its last value.

    \c Sensors.Sensor asks the statistics daemon for a sensor once, when its id is
    set, and then never again. That is not enough for hardware that comes and goes
    (a USB network adapter, a battery, a Bluetooth mouse):

    * the daemon forgets the subscription when the sensor disappears
      (`Client::sensorRemoved` drops it), and nothing subscribes again when the
      sensor returns, so no value ever arrives again - that is why reopening the
      widget's settings used to "fix" it;
    * and nothing in QML reports the disappearance. `SensorDaemonInterface` does
      forward the daemon's `sensorRemoved` signal, but `ksystemstats` fills it with
      `SensorProperty::path()`, which is `parent->path() + "/" + id` - and by the
      time the object is gone that parent path is empty, so the signal carries only
      "/chargePercentage" instead of "power/…/chargePercentage". Every consumer that
      matches it against a sensor id (the models included, and Plasma's own system
      monitor) silently fails to notice.

    Whether the sensor is still there therefore has to come from elsewhere: main.qml
    asks the daemon for the metadata of all configured sensors (see `aliveMap`
    there) and hands the answer down as \c aliveMap. Nothing here re-subscribes.

    Re-subscribing is what this file used to do, on a timer, by toggling
    \c enabled or by reassigning the id - and both are traps:

    * every change of the id makes `ksystemstats` keep one more subscription for
      the assigned id and never drop the old one, and every subscription shows up
      as another duplicate entry in the `newSensorData` payload of every update;
    * every `subscribe()` also makes libksysguard's `SensorDaemonInterface` append
      the id to its `subscribedSensors` list and never remove it. When
      `ksystemstats` restarts, the client re-subscribes that whole list, and the
      daemon keeps one `valueChanged` connection per entry: after a few hours the
      list holds thousands of copies per sensor and the frames sent to plasmashell
      grow to tens of thousands of entries, pinning it at 100 % CPU.

    The subscription must therefore be made once and then left alone, and a probe
    that drops the last subscriber is harmful on top of that: `ksystemstats`
    resets the sensor's value to the value it had when it was created whenever its
    subscriber count reaches zero. For a sensor that only reports on change (a
    battery percentage, say) that stale value sticks until the next change - which
    is how the mouse battery in the settings showed 0 %.
*/
QtObject {
    id: live

    property string sensorId: ""
    property int updateInterval: 1000

    /*!
        Sensor id -> whether the daemon still lists it, as handed over by main.qml.
        \c null (or an id that is not in the map) means "not known to be gone".
    */
    property var aliveMap: null

    /*!
        Emitted when a new value arrives, after the properties are updated. Not
        called "valueChanged": that is already the change signal of ::value.
    */
    signal valueReceived()

    //! what the Sensor object is subscribed to; only ever set when the id changes
    property string subscribedId: ""

    //! whether the daemon still knows this sensor
    readonly property bool alive: !(live.aliveMap && live.aliveMap[live.sensorId] === false)

    readonly property var sensor: Sensors.Sensor {
        sensorId: live.subscribedId
        updateRateLimit: Math.max(100, live.updateInterval)
        onValueChanged: live.valueReceived()
    }

    readonly property int status: sensor.status
    readonly property var value: sensor.value
    readonly property string formattedValue: sensor.formattedValue
    readonly property string name: sensor.name
    readonly property string shortName: sensor.shortName
    readonly property bool ready: sensor.status === Sensors.Sensor.Ready

    /*!
        What to draw: nothing at all once the sensor is known to be gone.
    */
    readonly property bool displayReady: live.alive && live.ready
    readonly property string displayText: live.displayReady ? live.formattedValue : ""

    //! guards against doing the same re-subscribe twice for one presence change
    property double lastResubscribe: 0

    /*!
        Subscribe again when the daemon has (re)listed this sensor.

        A sensor that did not exist yet when the widget subscribed - the mouse
        battery, whose kernel module loads a few seconds after the session starts -
        was never subscribed at all: `ksystemstats` did not know it, so the initial
        subscribe was silently dropped and `Sensor` stayed in the Loading state
        forever, showing "--" although the daemon had the sensor later. The same
        happens when a device is unplugged and plugged back in: the daemon drops
        the subscription when the sensor goes away and never renews it.

        So when the presence probe reports the sensor has appeared (alive went
        false -> true, or the first presence answer arrived while it was still not
        ready), subscribe once more. This is deliberately not periodic: doing it
        on every probe is what leaked the subscription list in libksysguard and
        made the frames explode after a daemon restart.
    */
    function resubscribe() {
        if (Date.now() - live.lastResubscribe < 1000 || live.subscribedId.length === 0) {
            return;
        }
        live.lastResubscribe = Date.now();
        live.sensor.enabled = false;
        live.sensor.enabled = true;
    }

    onAliveChanged: {
        if (live.alive) {
            live.resubscribe();
        }
    }

    //! whether the first presence answer has been seen for this sensor
    property bool presenceSeen: false

    onAliveMapChanged: {
        if (live.aliveMap !== null && !live.presenceSeen) {
            live.presenceSeen = true;
            if (live.alive && !live.ready) {
                live.resubscribe();
            }
        }
    }

    // a different sensor starts with a clean slate
    onSensorIdChanged: live.subscribedId = live.sensorId

    Component.onCompleted: live.subscribedId = live.sensorId
}
