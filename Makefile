.env:
	umask 077; printf 'VAULT_DEV_ROOT_TOKEN=%s\n' "$$(openssl rand -hex 16)" > .env

up: .env
	docker compose up -d --build --wait

test:
	./test.sh

logs:
	docker compose logs -f host-a host-b

down:
	docker compose down -v

.PHONY: up test logs down
