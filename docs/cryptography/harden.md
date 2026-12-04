# 密码学安全强化

## certbot

`/etc/letsencrypt/cli.ini`:

```init
elliptic-curve = secp384r1
```

## ssh

```shell
ssh-keygen -b 4096 -t rsa
ssh-keygen -b 521 -t ecdsa
ssh-keygen -t mldsa44-ed25519
```
