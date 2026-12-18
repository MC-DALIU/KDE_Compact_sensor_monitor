/*
    SPDX-FileCopyrightText: 2026 mcdaliu

    SPDX-License-Identifier: GPL-2.0-or-later
*/

import QtQuick
import QtQml
import QtQuick.Layouts

import "AlertRules.js" as AlertRules
import "SensorNames.js" as SensorNames
import "ShellUtils.js" as ShellUtils

import "PlaceholderRules.js" as PlaceholderRules
import "i18n"
import org.kde.kirigami as Kirigami
import org.kde.ksysguard.sensors as Sensors
import org.kde.plasma.core as PlasmaCore
import org.kde.plasma.plasmoid
import org.kde.plasma.plasma5support as Plasma5Support

/*!
    Compact Monitor - a TrafficMonitor-like hardware monitor for the Plasma panel.

    Everything the widget shows is a ksysguard sensor, the list of sensors, their
    order, labels and colors are configurable through the usual "Configure
    Compact Monitor..." entry of the widget's context menu.
*/
PlasmoidItem {
    id: root

    readonly property var sensorIds: Plasmoid.configuration.sensorIds
    readonly property var sensorLabels: Plasmoid.configuration.sensorLabels
    readonly property bool isEmpty: !root.sensorIds || root.sensorIds.length === 0

    Plasmoid.backgroundHints: PlasmaCore.Types.NoBackground
    Plasmoid.title: I18n.text("紧凑监视器")
    Plasmoid.configurationRequired: root.isEmpty && root.placeholderRules.length === 0

    readonly property string uiLanguage: Plasmoid.configuration.uiLanguage

    // the applet follows the configured language, or the system one when it is empty
    onUiLanguageChanged: I18n.setLanguage(root.uiLanguage)
    Component.onCompleted: I18n.setLanguage(root.uiLanguage)

    // The panel's applet container asks the applet item itself for its size
    // hints, so mirror what the compact representation needs.
    Layout.preferredWidth: (root.compactRepresentationItem && root.compactRepresentationItem.implicitWidth > 0)
                           ? root.compactRepresentationItem.implicitWidth
                           : Kirigami.Units.gridUnit * 3

    preferredRepresentation: Plasmoid.formFactor === PlasmaCore.Types.Planar ? fullRepresentation : compactRepresentation

    compactRepresentation: CompactRepresentation {
        placeholderContents: root.placeholderContents
        sensorAlive: root.sensorAlive
    }

    fullRepresentation: FullRepresentation {
        placeholderContents: root.placeholderContents
        sensorAlive: root.sensorAlive
    }

    toolTipMainText: I18n.text("紧凑监视器")
    // external content reaches the tool tip as well, so render it as plain text
    // (a PlasmoidItem property - "Plasmoid.toolTipTextFormat" does not exist)
    toolTipTextFormat: Text.PlainText
    toolTipSubText: root.buildToolTip()

    /*!
        Plasma's default tool tip layout shows at most eight lines of subText
        (core/DefaultToolTip.qml, maximumLineCount: 8), which quietly hides every
        sensor after the eighth one. A tool tip item replaces that layout and has
        no such limit.

        The item lives inside an invisible host so that it cannot paint over the
        widget before the tool tip takes it over.
    */
    toolTipItem: toolTipHost.content

    Item {
        id: toolTipHost

        visible: false

        readonly property alias content: toolTipContent

        ToolTipContent {
            id: toolTipContent

            title: root.toolTipMainText
            body: root.toolTipSubText
        }
    }

    // Sensors that are only used to build the tool tip, the visible
    // representations create their own ones.
    Instantiator {
        id: tipSensors

        model: root.sensorIds

        delegate: LiveSensor {
            required property string modelData

            sensorId: modelData
            updateInterval: Math.max(500, Plasmoid.configuration.updateInterval)
            aliveMap: root.sensorAlive
        }
    }

    // ---------------------------------------------------------- sensor presence

    /*!
        Which of the configured sensors the daemon currently knows about.

        Without this the widget cannot tell a sensor that is simply quiet from one
        whose hardware went away: libksysguard's `Sensor` keeps showing the last
        value and the daemon's `sensorRemoved` signal carries a broken id (see
        LiveSensor.qml).

        Asking the daemon for the metadata of all configured sensors answers that
        without touching any subscription. This used to be a per-sensor
        unsubscribe/subscribe probe living in LiveSensor, but that called
        `subscribe()` on every probe: libksysguard's `SensorDaemonInterface`
        appends the id to a `subscribedSensors` list on every subscribe and never
        removes it, so after a `ksystemstats` restart the whole accumulated list
        gets re-subscribed and the daemon keeps one `valueChanged` connection per
        entry - tens of thousands of duplicate readings per frame and plasmashell
        at 100 % CPU. It also dropped the subscriber count to zero on a regular
        basis, which makes the daemon reset the sensor's value to the value it was
        created with (a battery that only reports on change then reads 0 % until
        it changes again). One `busctl` call for all sensors every interval costs
        a few milliseconds and neither leaks nor resets anything.
    */
    property var sensorAlive: ({})
    property bool presenceReading: false
    property double presenceDeadline: 0
    property string probedIdsKey: ""

    readonly property int presenceInterval: 10000
    //! how long a `busctl` call may take before the next probe is allowed
    readonly property int presenceTimeout: 5000
    /*!
        No probe before the applet has settled: a probe started while it is still
        being built gets its `busctl` process torn down before it can answer (see
        the timer below).
    */
    readonly property double presenceStartDelay: Date.now() + 5000

    function probeSensorPresence() {
        if (root.presenceReading || Date.now() < root.presenceStartDelay) {
            return;
        }
        const ids = root.sensorIds || [];
        if (ids.length === 0) {
            if (Object.keys(root.sensorAlive).length > 0) {
                root.sensorAlive = ({});
            }
            root.probedIdsKey = "";
            return;
        }
        const quoted = [];
        for (let i = 0; i < ids.length; ++i) {
            quoted.push(ShellUtils.quote(String(ids[i])));
        }
        root.probedIdsKey = ids.join("\n");
        root.presenceReading = true;
        root.presenceDeadline = Date.now() + root.presenceTimeout;
        presenceReader.connectSource("busctl --user --json=short call org.kde.ksystemstats1"
                                     + " /org/kde/ksystemstats1 org.kde.ksystemstats1 sensors as "
                                     + ids.length + " " + quoted.join(" "));
    }

    function applySensorPresence(text) {
        let parsed = null;
        try {
            parsed = JSON.parse(String(text === undefined || text === null ? "" : text));
        } catch (error) {
            return; // keep the previous answer; the next probe will try again
        }
        const present = parsed && parsed.data ? parsed.data[0] : null;
        if (present === null || typeof present !== "object") {
            return;
        }
        const ids = root.sensorIds || [];
        const alive = {};
        let changed = Object.keys(root.sensorAlive).length !== ids.length;
        for (let i = 0; i < ids.length; ++i) {
            const id = String(ids[i]);
            alive[id] = Object.prototype.hasOwnProperty.call(present, id);
            if (root.sensorAlive[id] !== alive[id]) {
                changed = true;
            }
        }
        if (changed) {
            root.sensorAlive = alive;
        }
    }

    Plasma5Support.DataSource {
        id: presenceReader

        engine: "executable"
        connectedSources: []

        onNewData: function (source, data) {
            if (data["exit code"] === undefined) {
                return;
            }
            presenceReader.disconnectSource(source);
            root.presenceReading = false;
            if (data["exit code"] === 0) {
                root.applySensorPresence(data.stdout);
            }
        }
    }

    /*!
        The timer deliberately has no `triggeredOnStart`: a probe started while
        the applet is still being finished runs before the DataSource above has
        completed, and the source it connects is then torn down under it (its
        process is killed before it can answer). The first tick after the full
        interval is the first one that works, and until then every sensor counts
        as alive, exactly as before the first probe.
    */
    Timer {
        running: true
        repeat: true
        interval: root.presenceInterval
        onTriggered: root.probeSensorPresence()
    }

    // a probe that never answers must not stop the next ones for good
    Timer {
        running: root.presenceReading
        repeat: true
        interval: 1000
        onTriggered: {
            if (Date.now() > root.presenceDeadline) {
                root.presenceReading = false;
            }
        }
    }

    onSensorIdsChanged: {
        if ((root.sensorIds || []).join("\n") !== root.probedIdsKey) {
            root.probeSensorPresence();
        }
    }

    function labelFor(index) {
        const labels = root.sensorLabels || [];
        if (labels[index] !== undefined && labels[index] !== null && String(labels[index]).length > 0) {
            return String(labels[index]);
        }
        const sensorId = (root.sensorIds || [])[index];
        const auto = SensorNames.shortName(sensorId);
        if (auto.length > 0) {
            return auto;
        }
        const sensor = tipSensors.objectAt(index);
        if (!sensor) {
            return "";
        }
        return sensor.shortName.length > 0 ? sensor.shortName : sensor.name;
    }

    // ----------------------------------------------------------- external content

    /*!
        Placeholder areas. Every entry of the configuration describes one area and
        the file an external program writes into.

        All files are read by a single command per interval - one process, however
        many placeholders there are - because spawning a process per placeholder on
        a slow machine would be wasteful. A separator frames the output so that the
        contents cannot be confused with each other. Polling is used at all because
        the executable data engine only returns a command's output once it has
        finished, so a long-running "tail -f" would never deliver anything.
    */
    readonly property var placeholderRules: PlaceholderRules.decodeList(Plasmoid.configuration.placeholders)

    //! { "<encoded rule>": {"text": …, "color": …, "tooltip": …, "align": …} }
    property var placeholderContents: ({})
    property bool placeholderReading: false
    property string placeholderHome: ""
    property bool placeholderHomeRequested: false

    function placeholderFiles() {
        const files = [];
        for (let i = 0; i < root.placeholderRules.length; ++i) {
            files.push(PlaceholderRules.resolveFile(root.placeholderRules[i],
                                                    Plasmoid.configuration.placeholderDirectory,
                                                    root.placeholderHome));
        }
        return files;
    }

    //! "~" in the configured directory is expanded in a shell, once
    function ensurePlaceholderHome() {
        if (root.placeholderHome.length > 0 || root.placeholderHomeRequested) {
            return;
        }
        root.placeholderHomeRequested = true;
        homeReader.connectSource("printf %s \"$HOME\"");
    }

    function pollPlaceholders() {
        if (root.placeholderReading) {
            return;
        }
        const files = root.placeholderFiles();
        if (files.length === 0) {
            root.placeholderContents = ({});
            return;
        }
        root.ensurePlaceholderHome();
        if (root.placeholderHome.length === 0) {
            return; // the first poll waits for the home directory to arrive
        }
        // resolve again now that the home directory is known
        const resolved = root.placeholderFiles();
        const quoted = [];
        for (let i = 0; i < resolved.length; ++i) {
            quoted.push(ShellUtils.quote(resolved[i]));
        }
        root.placeholderReading = true;
        placeholderReader.connectSource(PlaceholderRules.frameCommand(quoted));
    }

    /*!
        One file's content as a message: a JSON object, or the whole file as plain
        text. Returns null for "nothing to show" and undefined for "unreadable,
        keep what we had" - a writer caught in the middle of writing should not
        make the area flicker.
    */
    function parsePlaceholderMessage(text) {
        const trimmed = String(text === undefined || text === null ? "" : text).trim();
        if (trimmed.length === 0) {
            return null;
        }
        if (trimmed.charAt(0) === "{") {
            let parsed = null;
            try {
                parsed = JSON.parse(trimmed);
            } catch (error) {
                return undefined;
            }
            if (parsed !== null && typeof parsed === "object") {
                return {
                    "text": parsed.text === undefined || parsed.text === null ? "" : String(parsed.text),
                    "color": parsed.color === undefined || parsed.color === null ? "" : String(parsed.color),
                    "tooltip": parsed.tooltip === undefined || parsed.tooltip === null ? "" : String(parsed.tooltip),
                    "align": parsed.align === undefined || parsed.align === null ? "" : String(parsed.align)
                };
            }
        }
        return {"text": trimmed, "color": "", "tooltip": "", "align": ""};
    }

    function applyPlaceholderOutput(text) {
        const contents = PlaceholderRules.parseFramed(text);
        const files = root.placeholderFiles();
        const result = {};
        for (let i = 0; i < root.placeholderRules.length; ++i) {
            const key = PlaceholderRules.encode(root.placeholderRules[i]);
            const message = root.parsePlaceholderMessage(contents[files[i]]);
            if (message === undefined) {
                result[key] = root.placeholderContents[key] !== undefined ? root.placeholderContents[key] : null;
            } else {
                result[key] = message;
            }
        }
        // publishing an update the display already shows would make it lay itself
        // out again for nothing, which matters once an area is refreshed often
        let changed = false;
        const keys = Object.keys(result);
        for (let i = 0; i < keys.length; ++i) {
            if (!PlaceholderRules.sameMessage(result[keys[i]], root.placeholderContents[keys[i]])) {
                changed = true;
                break;
            }
        }
        if (changed) {
            root.placeholderContents = result;
        }
    }

    Plasma5Support.DataSource {
        id: placeholderReader

        engine: "executable"
        connectedSources: []

        onNewData: function (source, data) {
            if (data["exit code"] === undefined) {
                return;
            }
            placeholderReader.disconnectSource(source);
            root.placeholderReading = false;
            root.applyPlaceholderOutput(data.stdout);
        }
    }

    Plasma5Support.DataSource {
        id: homeReader

        engine: "executable"
        connectedSources: []

        onNewData: function (source, data) {
            if (data["exit code"] === undefined) {
                return;
            }
            homeReader.disconnectSource(source);
            root.placeholderHome = String(data.stdout === undefined || data.stdout === null ? "" : data.stdout).trim();
        }
    }

    Timer {
        running: root.placeholderRules.length > 0
        repeat: true
        triggeredOnStart: true
        interval: Math.max(200, Plasmoid.configuration.placeholderInterval)
        onTriggered: root.pollPlaceholders()
    }

    // ------------------------------------------------------------ threshold alerts

    readonly property var alertRules: AlertRules.decodeList(Plasmoid.configuration.alerts)

    /*!
        Alert state, keyed by the rule itself rather than by its position.

        Reading Plasmoid.configuration can re-evaluate this binding even when the
        rules did not change (a config map is not a normal property), and keying
        by content keeps the "already notified" state across those re-evaluations
        instead of firing again.
    */
    property var alertState: ({})

    //! rules are evaluated as soon as a value arrives, even while the widget is not expanded
    onAlertRulesChanged: {
        const alive = {};
        for (let i = 0; i < root.alertRules.length; ++i) {
            alive[AlertRules.encode(root.alertRules[i])] = true;
        }
        const kept = {};
        for (const key in root.alertState) {
            if (alive[key] === true) {
                kept[key] = root.alertState[key];
            }
        }
        root.alertState = kept;
    }

    Instantiator {
        id: alertSensors

        model: root.alertRules

        delegate: LiveSensor {
            required property var modelData
            required property int index

            sensorId: modelData.sensorId
            updateInterval: Math.max(500, Plasmoid.configuration.updateInterval)
            aliveMap: root.sensorAlive
            onValueReceived: root.evaluateAlert(index)
        }
    }

    Plasma5Support.DataSource {
        id: notifier

        engine: "executable"
        connectedSources: []

        onNewData: function (source, data) {
            if (data["exit code"] !== undefined) {
                notifier.disconnectSource(source);
            }
        }
    }

    /*!
        Name to use for a sensor in a notification: the label from the sensor
        list when it is configured there, otherwise the recognized short name.
    */
    function sensorLabel(sensorId, sensor) {
        const ids = root.sensorIds || [];
        const labels = root.sensorLabels || [];
        const position = ids.indexOf(sensorId);
        if (position >= 0 && labels[position] !== undefined && labels[position] !== null
                && String(labels[position]).length > 0) {
            return String(labels[position]);
        }
        const auto = SensorNames.shortName(sensorId);
        if (auto.length > 0) {
            return auto;
        }
        if (sensor && sensor.name.length > 0) {
            return sensor.name;
        }
        return sensorId;
    }

    /*!
        Notifies when a rule starts to match. A value that hovers around the
        threshold does not notify over and over: after firing, the rule is
        disarmed until the value comes back past the threshold by the rule's
        deadband (hysteresis), and on top of that a notification is never sent
        more often than once per cooldown.
    */
    function evaluateAlert(index) {
        const rules = root.alertRules;
        if (index < 0 || index >= rules.length) {
            return;
        }
        const rule = rules[index];
        if (!rule.enabled) {
            return;
        }
        const sensor = alertSensors.objectAt(index);
        if (!sensor || !sensor.displayReady) {
            return;
        }
        const value = Number(sensor.value);
        if (isNaN(value)) {
            return;
        }

        const hysteresis = AlertRules.effectiveHysteresis(rule);
        const triggered = AlertRules.isTriggered(rule, value);
        const recovered = AlertRules.hasRecovered(rule, value, hysteresis);

        const key = AlertRules.encode(rule);
        const state = root.alertState[key] !== undefined
                ? root.alertState[key]
                : {"armed": true, "lastNotified": 0};
        const now = Date.now();

        if (triggered && state.armed) {
            // disarm first: the deadband has to be crossed before this rule may
            // fire again, however often the value wobbles over the threshold
            state.armed = false;
            if ((now - state.lastNotified) >= rule.cooldown * 1000) {
                state.lastNotified = now;
                root.notifyAlert(root.sensorLabel(rule.sensorId, sensor), rule, sensor);
            }
        } else if (!triggered && recovered) {
            state.armed = true;
        }
        root.alertState[key] = state;
    }

    /*!
        Sends a desktop notification through the freedesktop notification service
        (there is no QML API for it, so this uses gdbus through the executable
        data source, like other Plasma widgets do).
    */
    function notifyAlert(label, rule, sensor) {
        const title = rule.condition === "below"
                ? I18n.text("%1 低于阈值", label)
                : I18n.text("%1 超过阈值", label);
        const body = I18n.text("当前 %1（阈值 %2）", sensor.formattedValue, String(rule.threshold));
        const command = "gdbus call --session"
                + " --dest org.freedesktop.Notifications"
                + " --object-path /org/freedesktop/Notifications"
                + " --method org.freedesktop.Notifications.Notify"
                + " " + ShellUtils.quote(I18n.text("紧凑监视器"))
                + " 0 " + ShellUtils.quote("utilities-system-monitor")
                + " " + ShellUtils.quote(title)
                + " " + ShellUtils.quote(body)
                + " " + ShellUtils.quote("[]")
                + " " + ShellUtils.quote("{}")
                + " 5000";
        notifier.connectSource(command);
    }

    function buildToolTip() {
        const lines = [];
        for (let i = 0; i < root.placeholderRules.length; ++i) {
            const message = root.placeholderContents[PlaceholderRules.encode(root.placeholderRules[i])];
            if (message === null || message === undefined) {
                continue;
            }
            const external = String(message.tooltip || "").length > 0 ? String(message.tooltip) : String(message.text || "");
            if (external.length > 0) {
                lines.push(external);
            }
        }
        for (let i = 0; i < tipSensors.count; ++i) {
            const sensor = tipSensors.objectAt(i);
            if (!sensor) {
                continue;
            }
            const ready = sensor.displayReady && sensor.formattedValue.length > 0;
            const value = ready ? sensor.formattedValue : "--";
            const label = root.labelFor(i);
            lines.push(label.length > 0 ? label + " " + value : value);
        }
        return lines.join("\n");
    }
}
