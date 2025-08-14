
```
docker build -t snapdragon_build docker
docker run --rm -i -t -v "$PWD":/work snapdragon_build -u $(id -u) -g $(id -g)
```
