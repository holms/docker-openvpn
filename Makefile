.PHONY: help up pull down restart logs ps doctor add-client export-client list-clients revoke-client shell

help:
	@./vpnctl --help

up:
	@./vpnctl up

pull:
	@./vpnctl pull

down:
	@./vpnctl down

restart:
	@./vpnctl restart

logs:
	@./vpnctl logs

ps:
	@./vpnctl ps

doctor:
	@./vpnctl doctor

add-client:
	@test -n "$(NAME)" || { echo "usage: make add-client NAME=alice" >&2; exit 2; }
	@./vpnctl add "$(NAME)"

export-client:
	@test -n "$(NAME)" || { echo "usage: make export-client NAME=alice [FILE=alice.ovpn]" >&2; exit 2; }
	@./vpnctl export "$(NAME)" "$(FILE)"

list-clients:
	@./vpnctl list

revoke-client:
	@test -n "$(NAME)" || { echo "usage: make revoke-client NAME=alice [YES=1]" >&2; exit 2; }
	@if [ "$(YES)" = "1" ]; then ./vpnctl revoke "$(NAME)" --yes; else ./vpnctl revoke "$(NAME)"; fi

shell:
	@./vpnctl shell
