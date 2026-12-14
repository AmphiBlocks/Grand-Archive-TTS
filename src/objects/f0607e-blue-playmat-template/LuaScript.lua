function onLoad()
    Global.call("setMatSnapPoints", self)
    self.interactable = false
end

deck_text = ""

function setDecklistFromPlaymat(player, value, index)
  deck_text = value
end

function closeImportViewPlaymat(player, value, index)
  self.UI.setXml("")
end

function importDeckFromPlaymat(player, value, index)
  if deck_text=="" then
    broadcastToColor("Paste a FanOfIn, Shout, Silvie, Sleeved, Fractalofin, TCG Architect, or JSONBlob deck URL.", player.color, {.9,.6,.3})
  else
    Global.call("importDeckFromPlaymatRemote", {player=player, playmat=self, deck_text=deck_text})
  end
end

function ImportFinished()
  self.UI.setXml("")
end
