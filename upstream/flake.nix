{
  description = "McMonad built against the public contrib repositories";

  inputs = {
    mcmonad = {
      url = "path:..";
      inputs = {
        ask.follows = "ask";
        awake.follows = "awake";
        capture.follows = "capture";
        i3.follows = "i3";
        index.follows = "index";
        later.follows = "later";
        launcher.follows = "launcher";
        links.follows = "links";
        menu.follows = "menu";
        notice.follows = "notice";
        overlay.follows = "overlay";
        palinchron.follows = "palinchron";
        query.follows = "query";
        search.follows = "search";
        sway.follows = "sway";
        system.follows = "system";
        timer.follows = "timer";
        voice.follows = "voice";
        xmonad.follows = "xmonad";
      };
    };
    awake.url = "github:cognivore/mcmonad-contrib-awake";
    awake.inputs.nixpkgs.follows = "mcmonad/nixpkgs";
    ask = { url = "github:cognivore/mcmonad-contrib-ask"; flake = false; };
    capture = { url = "github:cognivore/mcmonad-contrib-capture"; flake = false; };
    i3 = { url = "github:cognivore/mcmonad-contrib-i3"; flake = false; };
    index = { url = "github:cognivore/mcmonad-contrib-index"; flake = false; };
    later = { url = "github:cognivore/mcmonad-contrib-later"; flake = false; };
    launcher = { url = "github:cognivore/mcmonad-contrib-launcher"; flake = false; };
    links = { url = "github:cognivore/mcmonad-contrib-links"; flake = false; };
    menu = { url = "github:cognivore/mcmonad-contrib-menu"; flake = false; };
    notice = { url = "github:cognivore/mcmonad-contrib-notice"; flake = false; };
    overlay = { url = "github:cognivore/mcmonad-contrib-overlay"; flake = false; };
    palinchron = { url = "github:cognivore/mcmonad-contrib-palinchron"; flake = false; };
    query = { url = "github:cognivore/mcmonad-contrib-query"; flake = false; };
    search = { url = "github:cognivore/mcmonad-contrib-search"; flake = false; };
    sway = { url = "github:cognivore/mcmonad-contrib-sway"; flake = false; };
    system = { url = "github:cognivore/mcmonad-contrib-system"; flake = false; };
    timer = { url = "github:cognivore/mcmonad-contrib-timer"; flake = false; };
    voice = { url = "github:cognivore/mcmonad-contrib-voice"; flake = false; };
    xmonad = { url = "github:cognivore/mcmonad-contrib-xmonad"; flake = false; };
  };

  outputs = { mcmonad, ... }: {
    inherit (mcmonad) packages apps checks homeManagerModules;
  };
}
