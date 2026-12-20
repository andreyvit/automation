package bridge

import "regexp"

type Navigation struct {
	Latitude  float64 `json:"latitude"`
	Longitude float64 `json:"longitude"`
}

func (n *Navigation) Valid() bool {
	return n != nil && n.Latitude >= -90 && n.Latitude <= 90 && n.Longitude >= -180 && n.Longitude <= 180
}

// A URL-open request alone never authorizes turn-by-turn directions.
var routeRequest = regexp.MustCompile(`(?i)^(?:(?:please|can you|could you|would you|пожалуйста|можешь|можете)[, ]+)*(?:navigate(?: me)?(?: to| home| there)|take me (?:to|home|there)|(?:start|launch|open) (?:yandex navigator|navigation)|(?:get|give me) directions to|(?:build|plan|start) (?:a |the )?route to|(?:построй|проложи|составь|открой|запусти)(?:те)?(?: мне)? маршрут|(?:открой|запусти|включи)(?:те)? (?:яндекс[ .-]?)?навиг(?:атор|ацию)|(?:довези|отвези|веди|проведи)(?:те)? меня)(?:[ ,:.!?]|$)`)

func WantsNavigation(text string) bool {
	body, voice := VoiceBody(text)
	return voice && routeRequest.MatchString(body) && !negative.MatchString(body)
}
