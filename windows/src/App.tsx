import React from "react";
import { HudView } from "./components/HudView";
import { PopupView } from "./components/PopupView";
import { SettingsView } from "./components/SettingsView";

export const App: React.FC = () => {
  const params = new URLSearchParams(window.location.search);
  const windowKind = params.get("window");

  if (windowKind === "settings") {
    return <SettingsView />;
  }
  if (windowKind === "hud") {
    return <HudView />;
  }
  return <PopupView />;
};

export default App;
